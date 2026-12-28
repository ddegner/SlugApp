import Foundation
import FrameReviewCore
import Observation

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
    private var initialCaptures: [PhotoCapture]
    fileprivate var handle: MetadataWorker.JobHandle? {
        didSet { initialCaptures = [] }
    }
    var captures: [PhotoCapture] { handle?.captures ?? initialCaptures }
    let operation: Operation
    @MainActor @Observable final class Completion {
        @ObservationIgnored fileprivate(set) var task: Task<Void, Never>?
        fileprivate(set) var result: MetadataBatch.Result?

        func followServerJob(_ run: @escaping @MainActor () async -> MetadataBatch.Result) {
            task = Task { result = await run() }
        }
    }

    let completion: Completion
    fileprivate weak var worker: MetadataWorker?
    var task: Task<Void, Never>? { completion.task }
    var result: MetadataBatch.Result? { completion.result }

    func writes(_ image: PhotoFile, in capture: PhotoCapture) -> Bool {
        worker?.jobWritesImage(jobID: id, image: image, in: capture) ?? false
    }

    init(_ operation: Operation, captures: [PhotoCapture]) {
        if case let .batch(execution, _) = operation { completion = execution.completion }
        else { completion = Completion() }
        self.operation = operation
        initialCaptures = captures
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

    var workflow: JobLogWorkflow {
        switch operation {
        case .save, .retry: .saveMetadata
        case .batch: .batchMetadata
        case .embed: .embedMetadata
        }
    }

    var policy: MetadataWritePolicy {
        switch operation {
        case let .save(_, policy), let .batch(_, policy): policy
        case .retry, .embed: .sidecarAndJPEG
        }
    }
}

/// Thin `@MainActor @Observable` adapter over `FrameReviewCore.MetadataWorker`.
/// Keeps only UI projections, history integration, and folder leases; all queue
/// admission, reservation release, file barriers, execution, retry
/// validation, interrupted-sidecar verification, and settlement live in `worker`.
@MainActor @Observable
final class MetadataSaveCoordinator {
    @ObservationIgnored let worker: MetadataWorker
    @ObservationIgnored var sidecarChecks: [String: Task<Void, Never>] = [:]
    var sidecarCheckWrites: [String: InterruptedSidecarWrite] = [:]

    @MainActor struct ProvisionalAutosaveSnapshot {
        let captureID: String
        let request: MetadataAutosave
        let edits: InspectorEdits
        let draft: MetadataDraft
        let policy: MetadataWritePolicy
        let readOrder: MetadataReadOrder
    }

    @MainActor final class FileCommand {
        typealias Access = MetadataWorker.FileAccess

        let selection: PhotoFileSelection
        let barrier: MetadataWorker.FileBarrier
        let earlierByCapture: [(captureIDs: Set<String>, task: Task<Void, Never>)]
        let provisionalProblems: [String: String]
        var provisionalAutosaves: [String: ProvisionalAutosaveSnapshot]

        var earlier: [Task<Void, Never>] { earlierByCapture.map(\.task) }
        var access: Access { barrier.access }
        var roots: [URL] { barrier.roots }
        var transferID: UUID? { barrier.transferID }
        var problem: String? { barrier.problem }
        var ids: Set<String> { Set(selection.captureIDs) }
        var failedRenames: Set<String> {
            get { barrier.failedRenames }
            set { barrier.failedRenames = newValue }
        }
        var hasEarlierDependencies: Bool { !earlierByCapture.isEmpty || barrier.hasEarlierDependencies }
        var earlierTransferIDs: Set<UUID> { barrier.earlierTransferIDs }
        var files: [MetadataWorker.FileBarrier] { barrier.earlierBarriers }

        func includes(_ id: String) -> Bool { barrier.includes(id) }

        init(_ selection: PhotoFileSelection, barrier: MetadataWorker.FileBarrier,
             earlierByCapture: [(captureIDs: Set<String>, task: Task<Void, Never>)],
             provisionalProblems: [String: String] = [:],
             provisionalAutosaves: [String: ProvisionalAutosaveSnapshot] = [:]) {
            self.selection = selection
            self.barrier = barrier
            self.earlierByCapture = earlierByCapture
            self.provisionalProblems = provisionalProblems
            self.provisionalAutosaves = provisionalAutosaves
        }
    }

    var fileCommands: [ObjectIdentifier: FileCommand] = [:]
    var executing: UUID? {
        _ = progressRevision
        return worker.executingWriterID
    }
    @ObservationIgnored private var editsByID: [UUID: PendingMetadataEdit] = [:] {
        didSet { progressRevision &+= 1 }
    }
    @ObservationIgnored let queuedActivityID = UUID()
    private var progressRevision: UInt64 = 0
    @ObservationIgnored var batchSidecarsReady: Set<String> = []
    var pendingEmbeddings: [UUID: PendingMetadataEmbedding] = [:]
    var interruptedSidecars: [String: InterruptedSidecarWrite] = [:]
    @ObservationIgnored var recoveryLeases: [UUID: FolderLease] = [:]
    @ObservationIgnored private var deferredTabs: Set<UUID> = []

    init(store: XMPStore = XMPStore(), images: XMPStore = XMPStore(qos: .utility)) {
        worker = MetadataWorker(store: store, images: images)
    }

    var generations: [String: Int] { worker.allGenerations() }

    func generation(for id: String) -> Int { worker.generation(for: id) }

    @discardableResult
    func advance(_ id: String) -> Int {
        worker.advanceGeneration(for: id)
    }

    func retainRecoveryLease(_ lease: FolderLease, for jobID: UUID) {
        recoveryLeases[jobID] = lease
    }

    func pruneRecoveryLease(for jobID: UUID) {
        let needed = pendingEmbeddings[jobID] != nil || interruptedSidecars.values.contains { $0.id == jobID }
        if !needed { recoveryLeases.removeValue(forKey: jobID) }
    }

    var hasWork: Bool { !sidecarChecks.isEmpty || !editsByID.isEmpty || worker.hasWork }

    func syncFromWorker(captureIDs: some Sequence<String>, marks: ReviewMarksStore) {
        for id in captureIDs {
            marks.setFailedWrites(worker.failedWrites(for: id), for: id)
        }
        syncRecoveryMirrors()
    }

    func syncRecoveryMirrors() {
        let nextPending = worker.allPendingEmbeddings()
        if !pendingEmbeddings.isEmpty || !nextPending.isEmpty {
            pendingEmbeddings = nextPending
        }
        let nextInterrupted = worker.allInterruptedSidecars()
        if !interruptedSidecars.isEmpty || !nextInterrupted.isEmpty {
            interruptedSidecars = nextInterrupted
        }
        if !recoveryLeases.isEmpty {
            for jobID in Array(recoveryLeases.keys) {
                pruneRecoveryLease(for: jobID)
            }
        }
    }

    func syncFailedWrites(_ issues: [URL: MetadataWriteIssue], for id: String) {
        worker.syncFailedWrites(issues, for: id)
    }

    func recordRejectedEdit(_ patch: XMPPatch, for capture: PhotoCapture, policy: MetadataWritePolicy,
                            reason: String, marks: ReviewMarksStore) {
        worker.recordRejectedEdit(patch, for: capture, policy: policy, reason: reason)
        marks.setError(reason, for: capture.id)
        marks.setFailedWrites(worker.failedWrites(for: capture.id), for: capture.id)
    }

    func followPhoto(from id: String, to photo: PhotoCapture) {
        worker.followPhoto(from: id, to: photo)
        syncRecoveryMirrors()
    }

    func write(for id: String) -> Task<Void, Never>? {
        worker.latestJobID(for: id).flatMap { editsByID[$0]?.task } ?? sidecarChecks[id]
    }

    var acceptedEdits: [PendingMetadataEdit] {
        _ = progressRevision
        return worker.activeJobIDs.compactMap { editsByID[$0] }
    }

    func hasAdmission(for id: String) -> Bool {
        worker.hasAdmission(for: id)
    }

    func followRename(_ moves: [String: PhotoCapture], from source: PhotoFileSelection, marks: ReviewMarksStore) {
        guard !moves.isEmpty else { return }
        let sourceBarrierID = fileCommands[ObjectIdentifier(source)]?.barrier.id
        worker.followRename(moves, excludingBarrier: sourceBarrierID)
        for file in fileCommands.values where file.selection !== source {
            file.selection.followRename(moves, from: source)
        }
        marks.followQueuedEdits(moves)
        syncRecoveryMirrors()
    }

    @discardableResult
    func requestStop(for id: UUID) -> PendingMetadataEdit? {
        guard let edit = editsByID[id] else { return nil }
        switch edit.operation {
        case let .batch(batch, _):
            batch.stopRequested = true
        case let .embed(progress):
            progress.stopRequested = true
        case .save, .retry:
            return nil
        }
        _ = worker.requestStop(for: id)
        return edit
    }

    /// Synchronously admit an edit into `MetadataWorker` and mirror its UI lifecycle on `@MainActor`.
    @discardableResult
    func register(
        _ edit: PendingMetadataEdit,
        marks: ReviewMarksStore,
        hooks baseHooks: MetadataWriteHooks = .init(),
        submit: (MetadataWriteHooks) -> MetadataWorker.JobHandle,
        complete: @escaping @MainActor (MetadataBatch.Result) -> Void,
        finished: @escaping @MainActor (Set<String>) -> Void
    ) -> Task<Void, Never> {
        var hooks = baseHooks
        let originalStart = baseHooks.onWritingStart
        let originalFinished = baseHooks.onFinished
        hooks.onWritingStart = { @MainActor [weak self] in
            self?.progressRevision &+= 1
            if let originalStart { await originalStart() }
        }
        hooks.onFinished = { @MainActor [weak self] result, released, cancelledWhileQueued in
            if let self {
                var affectedIDs = Set(edit.captures.map(\.id))
                for outcome in result.outcomes { affectedIDs.insert(outcome.id) }
                self.syncFromWorker(captureIDs: affectedIDs, marks: marks)
                edit.completion.result = result
            }
            await originalFinished?(result, released, cancelledWhileQueued)
            guard let self else { return }
            complete(result)
            self.editsByID.removeValue(forKey: edit.id)
            // Another edit may have been accepted while the completion hook ran.
            let stillReleased = released.filter { id in
                !self.worker.hasAdmission(for: id)
                    && !self.worker.hasSidecarCheck(for: id)
                    && self.sidecarChecks[id] == nil
            }
            marks.endWrites(stillReleased)
            finished(stillReleased)
        }
        let handle = submit(hooks)
        edit.handle = handle
        edit.worker = worker
        let task = Task {
            _ = await handle.wait()
        }
        edit.completion.task = task
        editsByID[edit.id] = edit
        marks.beginWrites(handle.captures.lazy.map(\.id))
        return task
    }

    func reconcileRetries(_ records: [UUID: PendingMetadataEmbedding], for entry: ReviewMarksEntry) {
        worker.syncFailedWrites(entry.failedWrites, for: entry.captureID)
        worker.reconcileRetries(records, for: entry.captureID)
        syncRecoveryMirrors()
    }

    func drainWrites() async {
        while hasWork {
            if let entry = editsByID.values.first { await entry.task?.value }
            else if let write = sidecarChecks.values.first { await write.value }
            else { await worker.drainWrites() }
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
        worker.beginExchange(exchange)
    }

    func finishExchange(_ exchange: MetadataExchange) -> Set<UUID> {
        let drained = worker.finishExchange(exchange)
        return finishExchange(drained: drained)
    }

    func finishExchange(drained: Bool) -> Set<UUID> {
        guard drained else { return [] }
        defer { deferredTabs.removeAll() }
        return deferredTabs
    }

    func retainingStagedFiles(in captures: [PhotoCapture], for tab: ReviewTab) -> [PhotoCapture]? {
        guard let visible = worker.retainingStagedFiles(in: captures, previousByID: tab.byID) else { return nil }
        deferredTabs.insert(tab.id)
        return visible
    }
}


extension Workspace {
    var reservedMetadataPhotoIDs: Set<String> {
        marksStore.pendingIDs.union(draftStore.pendingAutosaveIDs)
    }

    /// Build shared writer/recovery hooks for `MetadataWorker` so Workspace projects
    /// live UI state while `MetadataWorker` owns execution, exchanges, and settlement.
    func makeMetadataWriteHooks(
        in tab: ReviewTab,
        lease: FolderLease,
        onWritingStart: (@MainActor () -> Void)? = nil,
        onPreWrite: (@MainActor ([PhotoCapture]) async throws -> Void)? = nil,
        onMarkResolved: (@MainActor (MetadataMarkValue, [PhotoCapture]) -> Void)? = nil,
        onInspectorBaseline: (@MainActor (XMPSnapshot) -> Void)? = nil,
        onPrepared: (@MainActor ([MetadataBatchTarget], String?) -> Void)? = nil,
        onBatchProgress: (@MainActor (MetadataBatch.Progress, [MetadataBatchTarget]) async -> Void)? = nil,
        onEmbedVerified: (@MainActor (PhotoCapture, PhotoFile, PhotoFile) -> Void)? = nil,
        readMarksOverride: (@Sendable ([PhotoCapture], MetadataReadOrder) async throws -> [XMPReviewMarks?])? = nil,
        onTagsRead: (@MainActor ([(PhotoCapture, XMPReviewMarks)]) -> Void)? = nil,
        fallbackTag: (@MainActor (PhotoCapture) -> Bool)? = nil,
        onFinished: (@MainActor (MetadataBatch.Result, Bool) async -> Void)? = nil
    ) -> MetadataWriteHooks {
        MetadataWriteHooks(
            onWritingStart: onWritingStart.map { callback in
                { @Sendable in await MainActor.run { callback() } }
            },
            onPreWrite: onPreWrite.map { callback in
                { @Sendable photos in try await callback(photos) }
            },
            onMarkResolved: onMarkResolved.map { callback in
                { @Sendable mark, photos in await MainActor.run { callback(mark, photos) } }
            },
            onInspectorBaseline: onInspectorBaseline.map { callback in
                { @Sendable snapshot in await MainActor.run { callback(snapshot) } }
            },
            onPrepared: onPrepared.map { callback in
                { @Sendable targets, warning in await MainActor.run { callback(targets, warning) } }
            },
            onSidecar: { [self] capture, commit in
                await MainActor.run {
                    self.advanceTagRead(for: capture, after: commit)
                    let update: @Sendable (PhotoCapture) -> PhotoCapture = { commit.publishingSidecar(in: $0, reviewed: capture) }
                    for openTab in self.tabs { openTab.publishMetadataCapture(capture.id, updating: update) }
                    self.advanceHandoffMetadataCapture(capture.id, updating: update, workerAlreadyAdvanced: true)
                }
            },
            onPreparingImages: { [self] in
                await self.prepareArrangementForEmbedding(in: tab, lease: lease)
            },
            onExchanging: nil,
            onImageFinished: { [self] exchange, capture, file, updated, drained in
                await MainActor.run {
                    defer {
                        let deferred = self.metadataSaves.finishExchange(drained: drained)
                        for openTab in self.tabs where deferred.contains(openTab.id) { self.scan(openTab) }
                    }
                    guard let updated, let staged = exchange.staged else { return }
                    self.media.promoteCachedRenditions(from: staged, to: updated)
                    if staged.representsExchange(from: file, to: updated) {
                        self.retainArrangementAfterEmbedding(original: file, published: updated, capture: capture, in: tab, lease: lease)
                        self.publishMetadataImageRevision(updated, replacing: file, for: capture.id, in: tab, workerAlreadyAdvanced: true)
                    }
                }
            },
            onBatchProgress: onBatchProgress.map { callback in
                { @Sendable event, targets in await callback(event, targets) }
            },
            onEmbedVerified: onEmbedVerified.map { callback in
                { @Sendable capture, file, updated in await MainActor.run { callback(capture, file, updated) } }
            },
            onRetryRetained: { [self] failure in
                await MainActor.run {
                    if failure.canRetry {
                        self.metadataSaves.retainRecoveryLease(lease, for: failure.record.id)
                    }
                    self.metadataSaves.syncRecoveryMirrors()
                }
            },
            onInterruptedSidecarRecorded: { [self] record in
                await MainActor.run {
                    self.metadataSaves.retainRecoveryLease(lease, for: record.id)
                    self.metadataSaves.syncRecoveryMirrors()
                }
            },
            readMarksOverride: readMarksOverride,
            onTagsRead: onTagsRead.map { callback in
                { @Sendable pairs in await MainActor.run { callback(pairs) } }
            },
            fallbackTag: fallbackTag.map { callback in
                { @Sendable photo in await MainActor.run { callback(photo) } }
            },
            sidecarProblems: { [self] captures in
                await MainActor.run {
                    guard !self.sidecarWriteProblems.isEmpty || !self.metadataSaves.interruptedSidecars.isEmpty else { return [:] }
                    var problems: [String: String] = [:]
                    for capture in captures {
                        if let reason = self.sidecarWriteProblem(for: capture) { problems[capture.id] = reason }
                    }
                    return problems
                }
            },
            onFinished: onFinished.map { callback in
                { @Sendable result, _, cancelled in await callback(result, cancelled) }
            }
        )
    }

    @discardableResult
    func registerMetadataWork(
        _ edit: PendingMetadataEdit,
        history: ReviewHistoryAction? = nil,
        advancing: Bool = false,
        hooks: MetadataWriteHooks = .init(),
        submit: (MetadataWriteHooks) -> MetadataWorker.JobHandle
    ) -> Task<Void, Never> {
        metadataSaves.register(edit, marks: marksStore, hooks: hooks, submit: submit, complete: { result in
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
