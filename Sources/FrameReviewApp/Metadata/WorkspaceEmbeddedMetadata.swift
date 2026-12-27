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
        let captures = tab.editingTargets(in: surfaceMode ?? activeReviewMode).filter {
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
        let hooks = makeMetadataWriteHooks(
            in: tab,
            lease: lease,
            onPreWrite: { [self] captures in
                prepareMetadataReviewAction(history, captures: captures)
            },
            onEmbedVerified: { [self] capture, file, updated in
                progress.verified += 1
                let id = capture.id
                if updated != file {
                    if draftStore.draft(for: id)?.isDirty != true { setMetadataDraft(nil, for: id) }
                    draftStore.session(for: id).revision = nil
                    ratingVersions.removeValue(forKey: id)
                }
            },
            onFinished: { [self] result, _ in
                withExtendedLifetime(lease) {}
                if result.outcomes.contains(where: { $0.status == .uncertain }), tab.lease === lease,
                   tabs.contains(where: { $0 === tab }) { scan(tab) }
                await finishMetadataBatch(result, folder: lease.url, workflow: .embedMetadata, format: request.format)
            }
        )
        return registerMetadataWork(command, history: history, hooks: hooks) { workerHooks in
            metadataSaves.worker.submitEmbed(
                jobID: progress.jobID, captures: request.captures, folder: lease.url,
                format: request.format, recorder: history.recorder, hooks: workerHooks
            )
        }
    }

    /// Only an explicit Save may retry the remaining images of a verified sidecar edit.
    func retryableInspectorWrite(for capture: PhotoCapture) -> PendingMetadataEmbedding? {
        guard !metadataSaves.pendingEmbeddings.isEmpty, let draft = draftStore.draft(for: capture.id),
              draft.matches(capture) else { return nil }
        return metadataSaves.worker.retryableEmbedding(for: capture, sidecarVersion: draft.snapshot.version)
    }

    /// Save acts on the current editor. A new draft or paste takes precedence over a retry.
    func saveWouldRetry(_ record: PendingMetadataEmbedding) -> Bool {
        guard let photo = editingPhoto, photo.id == record.captureID, activeTab?.lease.url == record.folder,
              editorialPastes[photo.id] == nil, metadataSaveAction(in: activeReviewMode, displayed: photo).isEnabled,
              draftStore.session(for: photo.id).editsToSave.isEmpty else { return false }
        return retryableInspectorWrite(for: photo)?.id == record.id
    }

    func retryInspectorWrite(_ record: PendingMetadataEmbedding, for capture: PhotoCapture, in tab: ReviewTab) {
        let lease = metadataSaves.recoveryLeases[record.id] ?? tab.lease
        metadataSaves.retainRecoveryLease(lease, for: record.id)
        let readOrder = preferences.metadataReadOrder
        let history = beginReviewAction("metadata edit", leases: [lease], targets: [capture.id])
        let command = PendingMetadataEdit(.retry(history.id, record), captures: [capture])
        let hooks = makeMetadataWriteHooks(
            in: tab,
            lease: lease,
            onPreWrite: { [self] photos in
                prepareMetadataReviewAction(history, captures: photos)
            },
            onFinished: { [self] result, _ in
                withExtendedLifetime(lease) {}
                let current = tabs.lazy.compactMap { $0.byID[capture.id] }.first ?? capture
                if result.isSuccessful {
                    await reconcilePartialMarks(for: current, sidecarSnapshot: nil, readOrder: readOrder,
                                                commandID: history.id, in: tabs.first(where: { $0.byID[capture.id] != nil }))
                }
                if let problem = result.outcomes.first, let message = problem.detail {
                    reportMetadataSaveIssue(message, at: problem.affectedFile ?? current.primary.url, jobID: history.id)
                }
            }
        )
        registerMetadataWork(command, history: history, hooks: hooks) { workerHooks in
            metadataSaves.worker.submitRetry(
                jobID: history.id, record: record, capture: capture, folder: lease.url,
                recorder: history.recorder, hooks: workerHooks
            )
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
