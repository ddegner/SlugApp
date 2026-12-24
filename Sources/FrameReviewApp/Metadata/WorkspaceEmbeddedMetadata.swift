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

extension Workspace {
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
        let command = PendingMetadataEdit(.embed(progress), captures: request.captures)
        return enqueueMetadata(command, history: history) { [self] captures in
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
            let result = await writer.embedSavedMetadata(
                captures, format: request.format, jobID: progress.jobID,
                blocked: blocked, stopped: progress.shouldStop
            ) { @MainActor [self] capture, file, updated in
                progress.verified += 1
                let id = capture.id
                if updated != file {
                    if draftStore.draft(for: id)?.isDirty != true { setMetadataDraft(nil, for: id) }
                    draftStore.session(for: id).revision = nil
                    ratingVersions.removeValue(forKey: id)
                }
            }
            for outcome in result.outcomes where outcome.status.needsAttention {
                guard let file = outcome.files.first, file.outcome != .unattempted else { continue }
                marksStore.recordFailure(XMPPatch(), for: outcome.id, files: [file.url], message: outcome.detail,
                                         uncertain: file.outcome == .uncertain)
                if file.outcome == .uncertain, tab.lease === lease, tabs.contains(where: { $0 === tab }) { scan(tab) }
            }
            await finishMetadataBatch(result, folder: lease.url, workflow: .embedMetadata, format: request.format)
            return result
        }
    }

    func metadataWriter(
        in tab: ReviewTab, lease: FolderLease, recordingChanges: MetadataChangeRecorder?
    ) -> CaptureMetadataWriter {
        CaptureMetadataWriter(store: metadata, images: embeddingMetadataWriter,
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
                publishMetadataImageRevision(updated, replacing: file, for: capture.id, in: tab)
            }
        }
    }

    func undoOutstandingEmbeddings(for id: String, job: UUID) {
        for (file, issue) in marksStore.entry(for: id).failedWrites where !issue.publicationUncertain {
            let fields = Set(issue.sidecarEdits.compactMap { $0.value == job ? $0.key : nil })
            if !fields.isEmpty { marksStore.verifiedFields(fields, for: id, files: [file]) }
        }
        metadataSaves.pendingEmbeddings[job] = nil
    }

    /// Only an explicit Save may retry a direct edit whose publication failed.
    func retryableInspectorWrite(for capture: PhotoCapture) -> PendingMetadataEmbedding? {
        guard let version = draftStore.draft(for: capture.id)?.snapshot.version else { return nil }
        return metadataSaves.pendingEmbeddings.values.first {
            $0.captureID == capture.id && $0.remaining.first?.sidecarVersion == version
        }
    }

    func retryInspectorWrite(_ record: PendingMetadataEmbedding, for capture: PhotoCapture, in tab: ReviewTab) {
        let lease = tab.lease
        let history = beginReviewAction("metadata edit", leases: [lease], targets: [capture.id])
        let command = PendingMetadataEdit(.retry(history.id, record), captures: [capture])
        enqueueMetadata(command, history: history) { [self] photos in
            let current = photos[0]
            prepareMetadataReviewAction(history, captures: photos)
            let allowed = tab.lease === lease && !tab.isDriveDisconnected
                && retryableInspectorWrite(for: current)?.id == record.id
                && record.remaining.allSatisfy { marksStore.entry(for: current.id).failedWrites[$0.image.url]?.publicationUncertain == false }
            let writer = metadataWriter(in: tab, lease: lease, recordingChanges: history.recorder)
            let result = await writer.retry(record, for: current, jobID: history.id, allowed: allowed) { @MainActor [self] failure in
                retainFailedEmbedding(failure, directEdit: true)
            }
            if let problem = result.outcomes.first, let message = problem.detail {
                reportMetadataSaveIssue(message, at: problem.affectedFile ?? current.primary.url, jobID: history.id)
            }
            return result
        }
    }

    func retainFailedEmbedding(_ failure: MetadataProjectionFailure, directEdit: Bool) {
        let record = failure.record
        for target in record.remaining {
            let file = target.image.url
            let detail = file == failure.file ? failure.localizedDescription : "\(file.lastPathComponent). Embedding was not attempted."
            marksStore.recordFailure(target.recipe.patch, for: record.captureID, files: [file], message: detail,
                                     uncertain: file == failure.file && failure.outcome == .uncertain,
                                     sidecarJob: record.imageOnly ? nil : record.id)
        }
        if directEdit, !record.imageOnly {
            metadataSaves.pendingEmbeddings[record.id] = failure.outcome == .failed ? record : nil
        }
    }

    func metadataEmbeddingIssue(for capture: PhotoCapture, format: MetadataEmbeddingFormat) -> MetadataWriteIssue? {
        guard let file = format.member(of: capture) else { return nil }
        return marksStore.entry(for: capture.id).failedWrites[file.url]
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
            && !marksStore.entry(for: capture.id).failedWrites.values.contains(where: \.publicationUncertain)
    }
}
