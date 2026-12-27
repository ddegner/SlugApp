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
    private(set) var positions: [String: Int]
    private(set) var captures: [PhotoCapture]
    let operation: Operation
    private let reviewed: [MetadataBatchTarget]?
    @MainActor @Observable final class Completion {
        @ObservationIgnored fileprivate(set) var task: Task<Void, Never>?
        fileprivate(set) var result: MetadataBatch.Result?
    }

    let completion: Completion
    fileprivate var waitingForSource = false
    fileprivate var ready: CheckedContinuation<Void, Never>?
    var task: Task<Void, Never>? { completion.task }
    var result: MetadataBatch.Result? { completion.result }

    init(_ operation: Operation, captures: [PhotoCapture], reviewed: [MetadataBatchTarget]? = nil) {
        self.reviewed = reviewed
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

    func readsImportSource(_ image: PhotoFile, in capture: PhotoCapture) -> Bool {
        guard let index = positions[capture.id], reviewed?[index].jpegImport != nil else { return false }
        return image == capture.pairedJPEGMetadataSource
    }

    func writes(_ image: PhotoFile, in capture: PhotoCapture) -> Bool {
        guard let index = positions[capture.id] else { return false }
        // A paired JPEG can supply the import without being a write destination.
        if let reviewed { return reviewed[index].write.destinationURLs.contains(image.url) }
        switch operation {
        case let .save(_, policy), let .batch(_, policy):
            return policy.requestsProjection(of: image, in: capture)
        case let .retry(_, record):
            return record.remaining.contains { $0.image.url == image.url }
        case let .embed(progress):
            return progress.format.member(of: capture) == image
        }
    }

    func followRename(_ moves: [String: PhotoCapture]) {
        for (id, photo) in moves {
            if let index = positions[id] { captures[index] = photo }
        }
        positions = Dictionary(uniqueKeysWithValues: captures.enumerated().map { ($1.id, $0) })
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
    // An accepted file command waits only for work that preceded it.
    // Later edits wait outside the writer so other photos can still be saved.
    @MainActor final class FileCommand {
        enum Access: Equatable {
            case read, journal, image(pairedJPEG: Bool), editorialSnapshot, removal

            var pairedJPEG: Bool? {
                if case .image(let choice) = self { return choice }
                return nil
            }
        }

        let selection: PhotoFileSelection
        let access: Access
        let roots: [URL]
        let transferID: UUID?
        let earlier: [Task<Void, Never>]
        let explicitSources: [URL]?
        let files: [FileCommand]
        var failedRenames: Set<String> = []
        private(set) var edits: [PendingMetadataEdit] = []
        let problem: String?
        private var waiters: [CheckedContinuation<Void, Never>]?
        var ids: Set<String> { Set(selection.captureIDs) }

        func includes(_ id: String) -> Bool {
            selection.captureIDs.contains(id) || roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
        }

        func overlaps(_ edit: PendingMetadataEdit) -> Bool {
            if let pairedJPEG = access.pairedJPEG {
                return selection.captures.contains { edit.writes(reviewSource($0, pairedJPEG: pairedJPEG), in: $0) }
            }
            return edit.positions.keys.contains(where: includes)
        }

        init(_ selection: PhotoFileSelection, access: Access, roots: [URL], transferID: UUID?, earlier: [Task<Void, Never>],
             files: [FileCommand], problem: String?, explicitFiles: Bool, candidates: [PendingMetadataEdit]) {
            self.selection = selection
            self.access = access
            self.roots = roots
            self.transferID = transferID
            self.earlier = earlier
            self.files = files
            explicitSources = explicitFiles ? selection.captures.map(\.primary.url) : nil
            self.problem = problem
            waiters = []
            edits = candidates.filter(overlaps)
        }

        func wait() async {
            guard waiters != nil else { return }
            await withCheckedContinuation { waiters?.append($0) }
        }

        func finish() {
            let waiting = waiters
            waiters = nil
            waiting?.forEach { $0.resume() }
        }
    }

    var fileCommands: [ObjectIdentifier: FileCommand] = [:]
    @ObservationIgnored private var next = 0
    private(set) var executing: UUID?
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
        return admissions.keys.sorted().compactMap { admissions[$0] }
    }

    func hasAdmission(for id: String) -> Bool {
        lastByPhoto[id] != nil
    }

    func advanceAcceptedCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard lastByPhoto[id] != nil else { return }
        for edit in admissions.values where edit.id != executing { edit.advance(id, updating: update) }
    }

    func followRename(_ moves: [String: PhotoCapture], from source: PhotoFileSelection, marks: ReviewMarksStore) {
        guard !moves.isEmpty else { return }
        for file in fileCommands.values where file.selection !== source {
            file.selection.followRename(moves, from: source)
        }
        let edits = admissions.values.filter { edit in edit.positions.keys.contains { moves[$0] != nil } }
        let previous = lastByPhoto
        for id in moves.keys { lastByPhoto[id] = nil }
        for (id, photo) in moves {
            if let index = previous[id] { lastByPhoto[photo.id] = index }
        }
        for edit in edits { edit.followRename(moves) }
        marks.followQueuedEdits(moves)
    }

    // Keep FIFO order among ready edits. A file reader can park an edit,
    // including every later operation that overlaps any of its photos.
    private func runNext() {
        guard executing == nil else { return }
        var blocked = Set<String>()
        for edit in acceptedEdits {
            if edit.waitingForSource || !blocked.isDisjoint(with: edit.positions.keys) {
                blocked.formUnion(edit.positions.keys)
                continue
            }
            executing = edit.id
            edit.ready?.resume()
            edit.ready = nil
            return
        }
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
        let index = next
        next += 1
        let files = fileCommands.values.filter { $0.overlaps(edit) }
        edit.waitingForSource = !files.isEmpty
        let task = Task {
            for file in files { await file.wait() }
            if executing != edit.id {
                await withCheckedContinuation { ready in
                    edit.waitingForSource = false
                    edit.ready = ready
                    runNext()
                }
            }
            let result = await perform(edit.captures)
            let embeddedSavedMetadata = if case .embed = edit.operation { true } else { false }
            settleWrites(result, marks: marks, embeddedSavedMetadata: embeddedSavedMetadata)
            edit.completion.result = result
            complete(result)
            let released = Set(edit.positions.keys.filter { lastByPhoto[$0] == index })
            for id in released { lastByPhoto.removeValue(forKey: id) }
            admissions.removeValue(forKey: index)
            executing = nil
            runNext()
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
        runNext()
        return task
    }

    func retainRetry(_ failure: MetadataProjectionFailure) {
        let record = failure.record
        pendingEmbeddings[record.id] = failure.canRetry ? record : nil
    }

    /// Settle the writer's results before closing the Undo step or releasing any target.
    /// A stopped batch leaves untouched photos alone. Once one file was attempted,
    /// the remaining files of that photo are part of the same outstanding edit.
    private func settleWrites(_ result: MetadataBatch.Result, marks: ReviewMarksStore, embeddedSavedMetadata: Bool) {
        for outcome in result.outcomes {
            // A preflight failure belongs to the rejected photo. The rest of a
            // stopped batch has no result to settle, even though it lists files.
            guard outcome.status.needsAttention || marks.hasFailedWrite(for: outcome.id),
                  outcome.status != .unwritten || outcome.files.contains(where: { $0.outcome != .unattempted }) else { continue }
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
            if let entry = admissions.values.first { await entry.task?.value }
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
        return metadataSaves.enqueue(edit, marks: marksStore, perform: perform, complete: { result in
            guard let history else { return }
            self.finishMetadataReviewAction(history, succeeded: result.isSuccessful)
            ReviewTrace.record("metadata_history_finished")
            #if FRAME_REVIEW_UI_TEST_HOST
            if advancing, case let .save(_, policy) = edit.operation, let capture = edit.captures.first {
                ReviewUITestInputRecorder.didFinishSave(capture.filename, mode: policy, verified: result.isSuccessful)
            }
            #endif
        }) { released in
            if let capture = self.editingPhoto, released.contains(capture.id),
               self.marksStore.error(for: capture.id) == nil, self.inspectorDraft(for: capture) == nil {
                self.loadFocusedMetadata()
            }
        }
    }
}
