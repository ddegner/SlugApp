import Foundation
import FrameReviewCore
import Observation

/// Keep accepted targets independent of the window's current selection. Only
/// verified publications by this workspace can advance their file revisions.
@MainActor
final class PendingMetadataEdit {
    enum Operation {
        case save(UUID, MetadataWritePolicy)
        case batch(BatchTemplateExecution, MetadataWritePolicy)
        case embed(MetadataEmbeddingProgress)

        @MainActor var id: UUID {
            switch self {
            case let .save(id, _): id
            case let .batch(batch, _): batch.jobID
            case let .embed(embedding): embedding.jobID
            }
        }
    }

    var id: UUID { operation.id }
    let positions: [String: Int]
    private(set) var captures: [PhotoCapture]
    let operation: Operation

    init(_ operation: Operation, captures: [PhotoCapture]) {
        self.operation = operation
        self.captures = captures
        positions = Dictionary(uniqueKeysWithValues: captures.enumerated().map { ($1.id, $0) })
    }

    var jobStatus: JobStatus {
        switch operation {
        case .save:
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
            return policy.requestsProjection(of: image.kind, extension: image.url.pathExtension)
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
    @ObservationIgnored private var admissions: [Int: (edit: PendingMetadataEdit, task: Task<Void, Never>)] = [:] {
        didSet { progressRevision &+= 1 }
    }
    @ObservationIgnored let queuedActivityID = UUID()
    private var progressRevision: UInt64 = 0
    @ObservationIgnored let journal: MetadataEmbeddingJournal
    var recoveryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var inspected: Set<UUID> = []
    @ObservationIgnored var batchSidecarsReady: Set<String> = []
    var pendingEmbeddings: [UUID: InterruptedMetadataEmbedding] = [:]
    var embeddingIssues: [String: [URL: MetadataEmbeddingIssue]] = [:]
    var interruptedSidecars: [String: InterruptedSidecarWrite] = [:]

    @ObservationIgnored private var exchanges: [ObjectIdentifier: MetadataExchange] = [:]
    @ObservationIgnored private var deferredTabs: Set<UUID> = []

    init(support: URL) {
        journal = MetadataEmbeddingJournal(folder: support.appending(path: "MetadataWrites", directoryHint: .isDirectory))
    }

    @discardableResult
    func advance(_ id: String) -> Int {
        generations[id, default: 0] += 1
        return generations[id, default: 0]
    }

    var hasWork: Bool { !sidecarChecks.isEmpty || !recoveryTasks.isEmpty || !admissions.isEmpty }

    func write(for id: String) -> Task<Void, Never>? {
        lastByPhoto[id].flatMap { admissions[$0]?.task } ?? sidecarChecks[id]
    }

    var acceptedEdits: [PendingMetadataEdit] {
        _ = progressRevision
        return (first..<(first + admissions.count)).compactMap { admissions[$0]?.edit }
    }

    func hasAdmission(for id: String) -> Bool {
        lastByPhoto[id] != nil
    }

    func advanceAcceptedCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let last = lastByPhoto[id], last > first else { return }
        for index in (first + 1)...last { admissions[index]?.edit.advance(id, updating: update) }
    }

    /// Reserve before the first suspension, including tag reads, template preparation
    /// and preflight. Each job owns the writer through verification and Undo recording.
    @discardableResult
    func enqueue(
        _ edit: PendingMetadataEdit, marks: ReviewMarksStore,
        perform: @escaping @MainActor ([PhotoCapture]) async -> Void,
        finished: @escaping @MainActor (Set<String>) -> Void
    ) -> Task<Void, Never> {
        let index = first + admissions.count
        let previous = admissions[index - 1]?.task
        let task = Task {
            await previous?.value
            await perform(edit.captures)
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
        admissions[index] = (edit, task)
        marks.beginWrites(edit.positions.keys)
        return task
    }

    func drainWrites() async {
        while hasWork {
            if let recovery = recoveryTasks.values.first { await recovery.value }
            else if let entry = admissions[first + admissions.count - 1] { await entry.task.value }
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

    func schedule(
        _ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?, drafts: MetadataDraftStore,
        marks: ReviewMarksEntry, submitted: XMPMetadata?, cancel: () -> Void, begin: (String) -> ReviewHistoryAction,
        save: @escaping @MainActor () -> Void
    ) {
        let id = capture.id
        guard let draft = drafts.session(for: id).draft, (submitted.map { $0 != draft.value } ?? draft.isDirty),
              draft.invalidKeywordInput == nil,
              marks.error == nil else {
            if marks.isPending {
                drafts.autosaves[id]?.stopTimer()
            } else {
                cancel()
            }
            return
        }
        let request: MetadataAutosave
        if let scheduled = drafts.autosaves[id], scheduled.tab === tab, scheduled.lease === tab.lease, scheduled.history != nil,
           scheduled.matches(capture) {
            request = scheduled
        } else {
            cancel()
            let name = draft.value.caption == draft.baseline.caption ? "metadata edit" : "caption edit"
            let history = begin(name)
            request = MetadataAutosave(capture: capture, tab: tab, surfaceMode: surfaceMode ?? tab.mode, history: history)
            drafts.setAutosave(request, for: id)
        }
        request.schedule(on: drafts.clock) { [weak drafts, weak request] in
            guard let drafts, let request, drafts.autosaves[id] === request else { return }
            save()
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
        _ operation: PendingMetadataEdit.Operation, captures: [PhotoCapture],
        perform: @escaping @MainActor ([PhotoCapture]) async -> Void
    ) -> Task<Void, Never> {
        metadataSaves.enqueue(PendingMetadataEdit(operation, captures: captures), marks: marksStore, perform: perform) { released in
            for id in released { self.resumeMetadataAutosave(afterWriteTo: id) }
            if let capture = self.focusedCapture, released.contains(capture.id),
               self.marksStore.error(for: capture.id) == nil, self.inspectorDraft(for: capture) == nil {
                self.loadFocusedMetadata()
            }
        }
    }
}
