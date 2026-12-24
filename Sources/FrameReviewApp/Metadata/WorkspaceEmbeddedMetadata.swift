import Foundation
import FrameReviewCore
import Observation
import os

struct MetadataEmbeddingRequest {
    let format: MetadataEmbeddingFormat
    let tab: ReviewTab
    let lease: FolderLease
    let captures: [PhotoCapture]
}

@MainActor @Observable
final class MetadataEmbeddingProgress {
    let jobID: UUID
    let format: MetadataEmbeddingFormat
    let destination: String
    let total: Int
    var verified = 0
    @ObservationIgnored private let stop = OSAllocatedUnfairLock(initialState: false)
    var stopRequested = false { didSet { stop.withLock { [stopRequested] in $0 = stopRequested } } }
    nonisolated func shouldStop() -> Bool { stop.withLock { $0 } }

    init(jobID: UUID, format: MetadataEmbeddingFormat, destination: String, total: Int) {
        self.jobID = jobID
        self.format = format
        self.destination = destination
        self.total = total
    }

    var jobStatus: JobStatus {
        JobStatus(id: jobID, workflow: .embedMetadata, phase: stopRequested ? .stopping : .running,
                  progress: .init(completed: verified, total: total), destination: destination,
                  message: stopRequested ? "Finishing the current file." : "Writing saved metadata to \(format.rawValue) files.",
                  canStop: !stopRequested && verified < total)
    }
}

struct MetadataEmbeddingIssue: Equatable {
    let message: String
    let publicationUncertain: Bool
    var sidecarFields: Set<MetadataTemplateField> = []
}

struct InterruptedMetadataEmbedding {
    let record: PendingMetadataEmbedding
    let canRetry: Bool
    var canEmbedSavedMetadata = false
}

extension Workspace {
    static let metadataInspectionMessage = "Checking interrupted metadata writes. Try again in a moment."

    func embeddingRequest(in format: MetadataEmbeddingFormat, surfaceMode: ReviewMode? = nil) -> MetadataEmbeddingRequest? {
        guard let tab = activeTab, !tab.isLoading, tab.canWrite else { return nil }
        let captures = tab.selectedCaptures(in: surfaceMode ?? activeReviewMode).filter {
            !$0.requiresImageSidecar && format.member(of: $0) != nil
        }
        guard !captures.isEmpty, captures.allSatisfy({ canEmbedMetadata(for: $0, in: tab) }) else { return nil }
        return MetadataEmbeddingRequest(format: format, tab: tab, lease: tab.lease, captures: captures)
    }

    @discardableResult
    func embedMetadata(_ request: MetadataEmbeddingRequest) -> Task<Void, Never>? {
        let tab = request.tab
        let lease = request.lease
        guard !isQuitting, !hasReviewModal, tab.lease === lease,
              request.captures.allSatisfy({ canEmbedMetadata(for: $0, in: tab) }) else { return nil }
        let ids = Set(request.captures.map(\.id))
        let progress = MetadataEmbeddingProgress(jobID: UUID(), format: request.format,
                                                 destination: lease.url.path, total: ids.count)
        recordJobLog(jobID: progress.jobID, workflow: .embedMetadata, step: "Started",
                     message: "Embedding saved metadata in \(progress.total) \(request.format.rawValue) files.",
                     affectedPath: progress.destination)
        let history = beginReviewAction("metadata embedding on \(ids.count) \(ids.count == 1 ? "photo" : "photos")",
                                        leases: [lease], targets: ids, id: progress.jobID)
        return enqueueMetadata(.embed(progress), captures: request.captures) { [self] captures in
            prepareMetadataReviewAction(history, captures: captures)
            defer { withExtendedLifetime(lease) {} }
            let writer = metadataWriter(in: tab, lease: lease, recordingChanges: history.recorder)
            var blocked: [String: String] = [:]
            for capture in captures {
                if let issue = sidecarWriteProblem(for: capture) { blocked[capture.id] = issue }
                else if metadataEmbeddingIssue(for: capture, format: request.format)?.publicationUncertain == true {
                    blocked[capture.id] = XMPStoreError.conflict.localizedDescription
                }
            }
            let pending = Set(metadataSaves.pendingEmbeddings.values.map(\.record.captureID))
            let outcome = await writer.embedSavedMetadata(
                captures, format: request.format,
                blocked: blocked, pending: pending, stopped: progress.shouldStop
            ) { [self] receipt in await receiveSavedEmbedding(receipt, progress: progress) }
            let written = outcome.written
            let unchanged = outcome.verified.count - written
            let firstFailure = outcome.failure?.message
            let publicationUncertain = outcome.failure?.uncertain == true
            let stopped = outcome.stopped
            let failed = outcome.failure.map { $0.stage == .receipt ? 0 : 1 } ?? 0
            let untouched = ids.count - written - unchanged - failed
            if let issue = outcome.failure, issue.stage == .write {
                setMetadataEmbeddingIssue(.init(message: issue.message, publicationUncertain: issue.uncertain),
                                          for: captures[issue.index].id, file: issue.file)
            }
            if publicationUncertain, tab.lease === lease, tabs.contains(where: { $0 === tab }) { scan(tab) }
            if stopped || firstFailure != nil {
                let events = captures.enumerated().map { index, capture in
                    let url = request.format.member(of: capture)?.url ?? capture.primary.url
                    let issue = outcome.failure.flatMap { $0.index == index ? $0 : nil }
                    let state: OperationOutcome = index < outcome.verified.count ? .verified
                        : issue == nil ? .unattempted : publicationUncertain ? .uncertain : .failed
                    return JobLogEvent(jobID: progress.jobID, workflow: .embedMetadata, severity: issue == nil ? .info : .warning,
                                       step: "Embed · " + state.label, message: issue?.message ?? url.lastPathComponent,
                                       affectedPath: url.path)
                }
                try? await jobLog.recordRecovery(events)
            }
            let noun = request.format.rawValue + (written == 1 ? "" : "s")
            let failureText = publicationUncertain ? "couldn’t be confirmed" : "couldn’t be updated"
            let summary = "\(written) \(noun) updated, \(unchanged) unchanged, \(failed) \(failureText)."
                + (untouched > 0 ? " \(untouched) not attempted." : "")
            finishMetadataReviewAction(history, succeeded: firstFailure == nil && !stopped)
            let result = stopped ? "Embedding stopped. " + summary : summary
            let message = firstFailure.map { "\($0)\n\(result)" } ?? result
            showJobOutcome(JobStatus(id: progress.jobID, workflow: .embedMetadata,
                                     phase: firstFailure != nil ? .needsAttention : (stopped ? .stopped : .done),
                                     progress: .init(completed: written + unchanged, total: progress.total),
                                     destination: outcome.failure?.file.path ?? progress.destination, message: message))
        }
    }

    private func receiveSavedEmbedding(_ receipt: SavedMetadataEmbedding.Receipt, progress: MetadataEmbeddingProgress) {
        progress.verified += 1
        let id = receipt.capture.id
        let file = receipt.original
        completeMetadataReceipts(receipt.retired, destination: receipt.updated.url, message: "Current saved metadata embedded.")
        if receipt.resolved {
            var resolved = metadataSaves.embeddingIssues[id]?[file.url]?.sidecarFields ?? []
            setMetadataEmbeddingIssue(nil, for: id, file: file.url, resolvesUncertainty: true)
            for issue in metadataSaves.embeddingIssues[id, default: [:]].values { resolved.subtract(issue.sidecarFields) }
            marksStore.verifiedFields(resolved, for: id)
        }
        if receipt.updated != file {
            if draftStore.draft(for: id)?.isDirty != true { setMetadataDraft(nil, for: id) }
            draftStore.session(for: id).revision = nil
            ratingVersions.removeValue(forKey: id)
        }
    }

    private func completeMetadataReceipts(_ ids: some Sequence<UUID>, destination: URL?, message: String) {
        for id in ids {
            if let completed = metadataSaves.pendingEmbeddings.removeValue(forKey: id)?.record {
                for target in completed.remaining { marksStore.verified(target.recipe.patch, for: completed.captureID) }
            }
            showJobOutcome(JobStatus(id: id, workflow: .saveMetadata, phase: .done,
                                             destination: destination?.path, message: message))
        }
    }

    func metadataWriter(
        in tab: ReviewTab, lease: FolderLease, recordingChanges: MetadataChangeRecorder?
    ) -> CaptureMetadataWriter {
        CaptureMetadataWriter(store: metadata, images: embeddingMetadataWriter, journal: metadataSaves.journal,
                              folder: lease.url, recordingChanges: recordingChanges) { [self] event in
            await receiveMetadataWrite(event, in: tab, lease: lease)
        }
    }

    private func receiveMetadataWrite(_ event: CaptureMetadataWriter.Event, in tab: ReviewTab, lease: FolderLease) async {
        switch event {
        case .sidecar(let capture, let commit):
            let update: (PhotoCapture) -> PhotoCapture = { commit.publishingSidecar(in: $0, reviewed: capture) }
            for tab in tabs { tab.publishMetadataCapture(capture.id, updating: update) }
            advanceHandoffMetadataCapture(capture.id, updating: update)
        case .preparingImages:
            await prepareArrangementForEmbedding(in: tab, lease: lease)
        case .exchanging(let exchange):
            metadataSaves.beginExchange(exchange)
        case .finished(let exchange, let capture, let file, let updated):
            defer { finishMetadataExchange(exchange) }
            guard let updated, let staged = exchange.staged else { return }
            media.promoteCachedRenditions(from: staged, to: updated)
            if staged.representsExchange(from: file, to: updated) {
                retainArrangementAfterEmbedding(original: file, published: updated, capture: capture, in: tab, lease: lease)
                publishMetadataImageRevision(updated, replacing: file, for: capture.id)
            }
        case .verified(let id, let projection):
            // A successful label write cannot settle a failed rating.
            if marksStore.entry(for: id).failedFields.isSubset(of: projection.recipe.patch.writtenTemplateFields) {
                setMetadataEmbeddingIssue(nil, for: id, file: projection.image.url)
            }
        }
    }

    func commitCaptureMetadata(
        _ plan: CaptureMetadataWritePlan, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        writtenDraftValue: XMPMetadata? = nil,
        recordingChanges: MetadataChangeRecorder? = nil, jobID id: UUID = UUID()
    ) async throws -> (result: CaptureMetadataSidecarResult, pending: PendingMetadataEmbedding?) {
        let writer = metadataWriter(in: tab, lease: lease, recordingChanges: recordingChanges)
        do {
            let write = try await writer.commit(plan, for: capture, jobID: id, writtenDraftValue: writtenDraftValue)
            if case .embedImages = plan.mode, let saved = write.result.imageOnlyCapture, let writtenDraftValue {
                try await finishImageOnlyDraftReceipt(.init(source: capture.primary, writtenValue: writtenDraftValue),
                                                      id: id, version: plan.expectedVersion, for: saved)
            }
            return write
        } catch let failure as MetadataProjectionOutcome.Failure {
            receiveEmbeddingFailure(failure, batch: false)
            throw failure
        } catch let failure as XMPSidecarWriteFailure {
            if failure.publication == .uncertain, let intended = failure.intendedVersion {
                metadataSaves.interruptedSidecars[capture.id] = InterruptedSidecarWrite(
                    id: id, folder: lease.url, capture: capture, intendedVersion: intended, writtenDraftValue: writtenDraftValue
                )
                cancelMetadataAutosave(for: capture.id)
                marksStore.setError(InterruptedSidecarWrite.message, for: capture.id)
                reportMetadataSaveIssue(InterruptedSidecarWrite.message, at: capture.sidecar, jobID: id)
            }
            throw failure
        }
    }

    func embedAcceptedMetadata(
        _ record: PendingMetadataEmbedding?, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        recordingChanges: MetadataChangeRecorder? = nil
    ) async -> MetadataProjectionOutcome {
        let writer = metadataWriter(in: tab, lease: lease, recordingChanges: recordingChanges)
        let outcome = await writer.embed(record, for: capture)
        if let failure = outcome.failure { receiveEmbeddingFailure(failure, batch: false) }
        return outcome
    }

    func receiveEmbeddingFailure(_ failure: MetadataProjectionOutcome.Failure, batch: Bool) {
        let record = failure.record
        let id = record.captureID
        let message = failure.localizedDescription
        for target in record.remaining {
            let url = target.image.url
            let detail = url == failure.file ? message : "\(url.lastPathComponent). Embedding was not attempted."
            let fields = batch && record.imageOnly != true ? target.recipe.patch.writtenTemplateFields : []
            setMetadataEmbeddingIssue(.init(message: detail, publicationUncertain: record.uncertain.contains(url),
                                            sidecarFields: fields), for: id, file: url)
        }
        if !record.remaining.contains(where: { $0.image.url == failure.file }) {
            setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: failure.uncertain), for: id, file: failure.file)
        }
        guard !batch else { return }
        metadataSaves.pendingEmbeddings[record.id] = InterruptedMetadataEmbedding(
            record: record, canRetry: false, canEmbedSavedMetadata: record.uncertain.isEmpty && record.imageOnly != true
        )
        showJobOutcome(JobStatus(id: record.id, workflow: .saveMetadata, phase: .needsAttention,
                                 destination: failure.file.path, message: message),
                       logStep: failure.uncertain ? "Check manually" : "Embedding failed")
    }

    func metadataEmbeddingIssue(for capture: PhotoCapture, format: MetadataEmbeddingFormat) -> MetadataEmbeddingIssue? {
        guard let file = format.member(of: capture) else { return nil }
        return metadataSaves.embeddingIssues[capture.id]?[file.url]
    }

    private func setMetadataEmbeddingIssue(
        _ issue: MetadataEmbeddingIssue?, for id: String, file: URL, resolvesUncertainty: Bool = false
    ) {
        let previous = metadataSaves.embeddingIssues[id]?[file]
        var issue = issue
        if let previous { issue?.sidecarFields.formUnion(previous.sidecarFields) }
        guard previous != issue,
              previous?.publicationUncertain != true || issue?.publicationUncertain == true || resolvesUncertainty else { return }
        metadataSaves.embeddingIssues[id, default: [:]][file] = issue
        if metadataSaves.embeddingIssues[id]?.isEmpty == true { metadataSaves.embeddingIssues.removeValue(forKey: id) }
    }

    func recoverMetadataEmbeddings(in tab: ReviewTab) {
        guard !isQuitting, tab.canWrite, transferReservations != nil,
              !metadataSaves.inspected.contains(tab.id), metadataSaves.recoveryTasks[tab.id] == nil else { return }
        let lease = tab.lease
        let recovery = Task {
            defer { metadataSaves.recoveryTasks[tab.id] = nil }
            do {
                try await recoverInterruptedMetadataBatches(in: tab, lease: lease)
                let inspection = try await metadataSaves.journal.inspect(in: lease.url)
                guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                metadataSaves.inspected.insert(tab.id)
                for problem in inspection.problems {
                    reportMetadataSaveIssue("Couldn’t read an embedding record. \(problem.message)", at: problem.file)
                }
                let records = inspection.records
                var byCapture = Dictionary(grouping: records, by: \.captureID)
                var verifiedReceipts = Set<UUID>()
                for record in records {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                    guard let target = record.remaining.first, !marksStore.isWriting(record.captureID) else { continue }
                    guard let capture = tab.byID[record.captureID] else {
                        if record.imageOnly == true {
                            reportInterruptedMetadataEmbedding(record, message: "Reconnect the original capture to check the interrupted write.",
                                                               canRetry: false)
                        }
                        continue
                    }
                    let version: XMPVersion
                    do {
                        version = try await metadata.readReviewSidecar(for: capture).version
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
                        try await metadataSaves.journal.checkpoint(latest)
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
                          !marksStore.isWriting(record.captureID), !isQuitting else { continue }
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
                            verificationProblem = error.localizedDescription
                        }
                        if applied {
                            verifiedReceipts.insert(record.id)
                            continue
                        }
                    }
                    let message: String
                    if requiresVerification {
                        let instruction = record.uncertain.isEmpty && images != record.expectedImages
                            ? "The image files changed since this save. Check them before writing again."
                            : "A previous image write could not be confirmed. Check the sidecar and image before writing again."
                        message = record.lastFailure.map { "\($0) \(instruction)" } ?? instruction
                    } else if canRetry {
                        message = record.lastFailure ?? verificationProblem.map { "XMP sidecar saved. Couldn’t confirm the embedded metadata. \($0)" }
                            ?? "XMP sidecar saved. Image embedding was interrupted. Check the files before a new edit."
                    } else {
                        message = "The XMP sidecar changed after this save. Use Metadata → Embed Saved Metadata to write the current saved values."
                    }
                    reportInterruptedMetadataEmbedding(
                        record, message: message, canRetry: false,
                        publicationUncertain: requiresVerification
                    )
                }
                for id in verifiedReceipts {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting,
                          let record = byCapture.values.joined().first(where: { $0.id == id }) else { continue }
                    // Finish after inspection so links discovered later in the pass are
                    // retired with the verified receipt, regardless of directory order.
                    let completed = record.receiptIDs
                    try await metadataSaves.journal.retire(completed)
                    completeMetadataReceipts(completed, destination: record.remaining.first?.image.url,
                                             message: "Saved metadata was already embedded.")
                    for projection in record.remaining {
                        setMetadataEmbeddingIssue(nil, for: record.captureID, file: projection.image.url)
                    }
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: lease.url)
            }
        }
        metadataSaves.recoveryTasks[tab.id] = recovery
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
            guard record.uncertain.isEmpty, try await metadata.readReviewSidecar(for: capture).version == sidecarVersion else {
                throw XMPStoreError.conflict
            }
            record.intendedImageVersions = nil
            if record.remaining.isEmpty, let draft = record.editorialDraft {
                try await finishImageOnlyDraftReceipt(draft, id: record.id, version: record.previousSidecarVersion, for: capture)
            } else {
                try await metadataSaves.journal.checkpoint(record)
            }
            if record.remaining.isEmpty {
                metadataSaves.pendingEmbeddings.removeValue(forKey: record.id)
                for target in original.remaining {
                    setMetadataEmbeddingIssue(nil, for: capture.id, file: target.image.url, resolvesUncertainty: true)
                }
                showJobOutcome(JobStatus(id: record.id, workflow: .saveMetadata, phase: .done,
                                                 destination: capture.primary.url.path, message: "Embedded metadata saved."))
            } else {
                reportInterruptedMetadataEmbedding(record, message: "Embedding stopped. Published changes were kept. Check the files before making a new edit.",
                                                   canRetry: false, publicationUncertain: false)
            }
        } catch {
            reportInterruptedMetadataEmbedding(original, message: "The interrupted image write could not be confirmed. \(error.localizedDescription)",
                                               canRetry: false)
        }
    }

    private func finishImageOnlyDraftReceipt(
        _ editorial: PendingMetadataEmbedding.EditorialDraft, id jobID: UUID, version: XMPVersion?, for capture: PhotoCapture
    ) async throws {
        let id = capture.id
        if let draft = draftStore.draft(for: id), draft.isDirty, draft.source == editorial.source || draft.source == capture.primary {
            let review = try await metadata.readReviewMetadata(for: capture, readOrder: preferences.metadataReadOrder)
            guard review.snapshot.version == version, review.sidecarWriteError == nil else {
                throw XMPStoreError.conflict
            }
            restoreVerifiedImageOnlyDraft(editorial, for: capture, review: review)
        }
        if let checkpoint = flushMetadataDrafts(), !(await checkpoint.value) {
            throw CocoaError(.fileWriteUnknown)
        }
        try await metadataSaves.journal.retire([jobID])
    }

    func reportInterruptedMetadataEmbedding(
        _ record: PendingMetadataEmbedding, message: String, canRetry: Bool,
        publicationUncertain: Bool? = nil
    ) {
        let uncertain = publicationUncertain ?? !canRetry
        metadataSaves.pendingEmbeddings[record.id] = InterruptedMetadataEmbedding(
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
        // A failed projection already reported the exact file and verification step.
        guard !reviewActivity.outcomes.contains(where: {
            $0.id == jobID && $0.phase == .needsAttention && $0.message == message
        }) else { return }
        showJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .needsAttention,
                                         destination: file.path, message: message))
    }

    func finishMetadataExchange(_ exchange: MetadataExchange) {
        let deferred = metadataSaves.finishExchange(exchange)
        for tab in tabs where deferred.contains(tab.id) { scan(tab) }
    }

    func retainingStagedMetadataFile(in captures: [PhotoCapture], for tab: ReviewTab) -> [PhotoCapture]? {
        metadataSaves.retainingStagedFiles(in: captures, for: tab)
    }

    private func canEmbedMetadata(for capture: PhotoCapture, in tab: ReviewTab) -> Bool {
        !capture.requiresImageSidecar && capture.reviewSidecar != nil && canWriteMetadata(for: capture, in: tab)
            && draftStore.draft(for: capture.id)?.isDirty != true && !hasPendingEditorialPaste(for: capture.id)
            && selectionHandoffBlock(for: capture) == nil
            && metadataSaves.embeddingIssues[capture.id]?.values.contains(where: \.publicationUncertain) != true
    }
}
