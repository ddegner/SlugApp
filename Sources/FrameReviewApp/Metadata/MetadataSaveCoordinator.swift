import Foundation
import FrameReviewCore
import Observation

extension PendingMetadataEmbedding {
    /// A retry writes its whole recipe. Never replay a field already settled
    /// by a later command, even if another field on the image still failed.
    func stillOwes(_ projection: CaptureMetadataProjection, in issues: [URL: MetadataWriteIssue]) -> Bool {
        guard let issue = issues[projection.image.url], !issue.publicationUncertain else { return false }
        let fields = (requestedEdit ?? projection.recipe).writtenTemplateFields
        return !fields.isEmpty && fields.allSatisfy { issue.sidecarEdits[$0] == id }
    }
}

/// Keep accepted targets independent of the window's current selection. Only
/// verified publications by this workspace can advance their file revisions.
@MainActor
final class PendingMetadataEdit {
    enum Operation {
        case save(UUID, MetadataWritePolicy)
        case retry(UUID, PendingMetadataEmbedding)
        case batch(BatchTemplateExecution, MetadataWritePolicy)
        case embed(MetadataEmbeddingProgress)

        @MainActor var id: UUID {
            switch self {
            case let .save(id, _), let .retry(id, _): id
            case let .batch(batch, _): batch.jobID
            case let .embed(embedding): embedding.jobID
            }
        }
    }

    var id: UUID { operation.id }
    let positions: [String: Int]
    private(set) var captures: [PhotoCapture]
    let operation: Operation
    @MainActor @Observable final class Completion {
        @ObservationIgnored fileprivate(set) var task: Task<Void, Never>?
        fileprivate(set) var result: MetadataBatch.Result?
    }

    let completion: Completion
    var task: Task<Void, Never>? { completion.task }
    var result: MetadataBatch.Result? { completion.result }

    init(_ operation: Operation, captures: [PhotoCapture]) {
        if case let .batch(execution, _) = operation { completion = execution.completion }
        else { completion = Completion() }
        self.operation = operation
        self.captures = captures
        positions = Dictionary(uniqueKeysWithValues: captures.enumerated().map { ($1.id, $0) })
    }

    var jobStatus: JobStatus {
        switch operation {
        case .save, .retry:
            JobStatus(id: id, workflow: .saveMetadata, phase: .running,
                      message: captures.count == 1 ? captures[0].filename : "\(captures.count) photos")
        case let .batch(batch, _): batch.jobStatus
        case let .embed(embedding): embedding.jobStatus
        }
    }

    func writes(_ image: PhotoFile, in capture: PhotoCapture) -> Bool {
        guard positions[capture.id] != nil else { return false }
        switch operation {
        case let .save(_, policy), let .batch(_, policy):
            return policy.requestsProjection(of: image, in: capture)
        case let .retry(_, record):
            return record.remaining.contains { $0.image.url == image.url }
        case let .embed(progress):
            return progress.format.member(of: capture) == image
        }
    }

    func advance(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = positions[id] else { return }
        captures[index] = update(captures[index])
    }
}

@MainActor @Observable
final class MetadataSaveCoordinator {
    @ObservationIgnored var generations: [String: Int] = [:]
    // Read-only checks of interrupted saves can finish independently of the edit queue.
    @ObservationIgnored var sidecarChecks: [String: Task<Void, Never>] = [:]
    // FIFO positions stay contiguous. A completed job can release its captures
    // immediately, even if a later job is blocked on a slow volume.
    @ObservationIgnored private var first = 0
    @ObservationIgnored private var lastByPhoto: [String: Int] = [:]
    @ObservationIgnored private var admissions: [Int: PendingMetadataEdit] = [:] {
        didSet { progressRevision &+= 1 }
    }
    @ObservationIgnored let queuedActivityID = UUID()
    private var progressRevision: UInt64 = 0
    @ObservationIgnored var batchSidecarsReady: Set<String> = []
    var pendingEmbeddings: [UUID: PendingMetadataEmbedding] = [:]
    var interruptedSidecars: [String: InterruptedSidecarWrite] = [:]

    @ObservationIgnored private var exchanges: [ObjectIdentifier: MetadataExchange] = [:]
    @ObservationIgnored private var deferredTabs: Set<UUID> = []

    @discardableResult
    func advance(_ id: String) -> Int {
        generations[id, default: 0] += 1
        return generations[id, default: 0]
    }

    var hasWork: Bool { !sidecarChecks.isEmpty || !admissions.isEmpty }

    func followPhoto(from id: String, to photo: PhotoCapture) {
        for (job, record) in pendingEmbeddings where record.captureID == id {
            pendingEmbeddings[job]?.followRegroupedPhoto(photo)
        }
        if var interrupted = interruptedSidecars.removeValue(forKey: id) {
            interrupted.capture = photo
            interruptedSidecars[photo.id] = interrupted
        }
    }

    func write(for id: String) -> Task<Void, Never>? {
        lastByPhoto[id].flatMap { admissions[$0]?.task } ?? sidecarChecks[id]
    }

    var acceptedEdits: [PendingMetadataEdit] {
        _ = progressRevision
        return (first..<(first + admissions.count)).compactMap { admissions[$0] }
    }

    func hasAdmission(for id: String) -> Bool {
        lastByPhoto[id] != nil
    }

    func advanceAcceptedCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let last = lastByPhoto[id], last > first else { return }
        for index in (first + 1)...last { admissions[index]?.advance(id, updating: update) }
    }

    /// Reserve before the first suspension, including tag reads, template preparation
    /// and preflight. Each job owns the writer through verification and Undo recording.
    @discardableResult
    func enqueue(
        _ edit: PendingMetadataEdit, marks: ReviewMarksStore,
        perform: @escaping @MainActor ([PhotoCapture]) async -> MetadataBatch.Result,
        complete: @escaping @MainActor (MetadataBatch.Result) -> Void,
        finished: @escaping @MainActor (Set<String>) -> Void
    ) -> Task<Void, Never> {
        let index = first + admissions.count
        let previous = admissions[index - 1]?.task
        let task = Task {
            await previous?.value
            let result = await perform(edit.captures)
            let embeddedSavedMetadata = if case .embed = edit.operation { true } else { false }
            settleWrites(result, marks: marks, embeddedSavedMetadata: embeddedSavedMetadata)
            edit.completion.result = result
            complete(result)
            let released = Set(edit.positions.keys.filter { lastByPhoto[$0] == index })
            for id in released { lastByPhoto.removeValue(forKey: id) }
            admissions.removeValue(forKey: index)
            first += 1
            marks.endWrites(released)
            finished(released)
        }
        for id in edit.positions.keys {
            lastByPhoto[id] = index
            advance(id)
        }
        edit.completion.task = task
        admissions[index] = edit
        marks.beginWrites(edit.positions.keys)
        return task
    }

    func retainRetry(_ failure: MetadataProjectionFailure) {
        let record = failure.record
        guard !record.imageOnly else { return }
        pendingEmbeddings[record.id] = failure.outcome == .failed ? record : nil
    }

    /// Settle the writer's results before closing the Undo step or releasing any target.
    /// A stopped batch leaves untouched photos alone. Once one file was attempted,
    /// the remaining files of that photo are part of the same outstanding edit.
    private func settleWrites(_ result: MetadataBatch.Result, marks: ReviewMarksStore, embeddedSavedMetadata: Bool) {
        for outcome in result.outcomes {
            guard outcome.status.needsAttention || marks.hasFailedWrite(for: outcome.id),
                  outcome.files.contains(where: { $0.outcome != .unattempted }) else { continue }
            let message = interruptedSidecars[outcome.id] == nil ? outcome.detail : InterruptedSidecarWrite.message
            marks.recordWrite(fields: outcome.edit?.writtenTemplateFields ?? [], for: outcome.id, files: outcome.files,
                              message: message, sidecarJob: outcome.sidecarJob, embeddedSavedMetadata: embeddedSavedMetadata)
            reconcileRetries(pendingEmbeddings, for: marks.entry(for: outcome.id))
        }
    }

    /// Save and history replay use the same remaining destinations.
    func reconcileRetries(_ records: [UUID: PendingMetadataEmbedding], for entry: ReviewMarksEntry) {
        for (job, record) in records where record.captureID == entry.captureID {
            var retry = record
            retry.remaining = record.remaining.filter { record.stillOwes($0, in: entry.failedWrites) }
            pendingEmbeddings[job] = retry.remaining.isEmpty ? nil : retry
        }
    }

    func drainWrites() async {
        while hasWork {
            if let entry = admissions[first + admissions.count - 1] { await entry.task?.value }
            else if let write = sidecarChecks.values.first { await write.value }
        }
    }

    func drainAutosaves(for ids: [String], finish: (String) -> Void) async {
        while !Task.isCancelled {
            for id in ids { finish(id) }
            guard let write = ids.lazy.compactMap({ self.write(for: $0) }).first else { return }
            await write.value
        }
    }

    @discardableResult
    func beginExchange(_ exchange: MetadataExchange = MetadataExchange()) -> MetadataExchange {
        exchanges[ObjectIdentifier(exchange)] = exchange
        return exchange
    }

    func finishExchange(_ exchange: MetadataExchange) -> Set<UUID> {
        exchanges.removeValue(forKey: ObjectIdentifier(exchange))
        guard exchanges.isEmpty else { return [] }
        defer { deferredTabs.removeAll() }
        return deferredTabs
    }

    func retainingStagedFiles(in captures: [PhotoCapture], for tab: ReviewTab) -> [PhotoCapture]? {
        guard !exchanges.isEmpty else { return nil }
        var visible = captures
        var changed = false
        for exchange in exchanges.values {
            guard let staged = exchange.staged else { continue }
            for index in visible.indices {
                let capture = visible[index]
                guard let previous = tab.byID[capture.id],
                      let prior = staged.retainingOriginal(in: capture, from: previous) else { continue }
                visible[index] = prior
                deferredTabs.insert(tab.id)
                changed = true
                break
            }
        }
        return changed ? visible : nil
    }
}


extension Workspace {
    var reservedMetadataPhotoIDs: Set<String> {
        marksStore.pendingIDs.union(draftStore.pendingAutosaveIDs)
    }

    @discardableResult
    func enqueueMetadata(
        _ edit: PendingMetadataEdit, history: ReviewHistoryAction? = nil, advancing: Bool = false,
        perform: @escaping @MainActor ([PhotoCapture]) async -> MetadataBatch.Result
    ) -> Task<Void, Never> {
        metadataSaves.enqueue(edit, marks: marksStore, perform: perform, complete: { result in
            guard let history else { return }
            self.finishMetadataReviewAction(history, succeeded: result.isSuccessful)
            ReviewTrace.record("metadata_history_finished")
            #if FRAME_REVIEW_UI_TEST_HOST
            if advancing, case let .save(_, policy) = edit.operation, let capture = edit.captures.first {
                ReviewUITestInputRecorder.didFinishSave(capture.filename, mode: policy, verified: result.isSuccessful)
            }
            #endif
        }) { released in
            if let capture = self.focusedCapture, released.contains(capture.id),
               self.marksStore.error(for: capture.id) == nil, self.inspectorDraft(for: capture) == nil {
                self.loadFocusedMetadata()
            }
        }
    }
}
