import Foundation
import FrameReviewCore
import Observation
import os

/// The writer reports the staged inode immediately before exchange on its own executor.
/// A folder refresh can then recognize this revision until the main actor verifies the result.
final class MetadataExchange: Sendable {
    private let candidate = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
    var staged: StagedMetadataEmbedding? { candidate.withLock { $0 } }
    func record(_ value: StagedMetadataEmbedding) { candidate.withLock { $0 = value } }
}

/// Keep accepted targets independent of the window's current selection. Only
/// verified publications by this workspace can advance their file revisions.
@MainActor
final class PendingMetadataEdit {
    let ids: Set<String>
    var value: ReviewMarkValue?
    var started = false
    let mode: ReviewMode
    private(set) var captures: [PhotoCapture]
    let policy: MetadataWritePolicy
    let order: MetadataReadOrder
    let lease: FolderLease

    init(_ captures: [PhotoCapture], value: ReviewMarkValue?, mode: ReviewMode,
         policy: MetadataWritePolicy, order: MetadataReadOrder, lease: FolderLease) {
        self.value = value
        self.mode = mode
        self.captures = captures
        ids = Set(captures.map(\.id))
        self.policy = policy
        self.order = order
        self.lease = lease
    }

    func advance(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard ids.contains(id), let index = captures.firstIndex(where: { $0.id == id }) else { return }
        captures[index] = update(captures[index])
    }
}

@MainActor @Observable
final class MetadataSaveCoordinator {
    @ObservationIgnored var generations: [String: Int] = [:]
    @ObservationIgnored var writes: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var admissions: [UUID: (edit: PendingMetadataEdit, task: Task<Void, Never>)] = [:]
    var pendingMarks: [String: ReviewMarkWrite] = [:]
    @ObservationIgnored let journal: MetadataEmbeddingJournal
    @ObservationIgnored let imageQueue = MetadataImageWriteQueue()
    @ObservationIgnored private(set) var recoveryTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var recovering: Set<UUID> = []
    @ObservationIgnored var inspected: Set<UUID> = []
    @ObservationIgnored var manualWriteID: UUID?
    @ObservationIgnored var batchSidecarsReady: Set<String> = []
    var pendingEmbeddings: [UUID: InterruptedMetadataEmbedding] = [:]
    var embeddingIssues: [String: [URL: MetadataEmbeddingIssue]] = [:]
    var interruptedSidecars: [String: InterruptedSidecarWrite] = [:]

    @ObservationIgnored private var exchanges: [ObjectIdentifier: MetadataExchange] = [:]
    @ObservationIgnored private var deferredTabs: Set<UUID> = []

    init(support: URL) {
        journal = MetadataEmbeddingJournal(folder: support.appending(path: "MetadataWrites", directoryHint: .isDirectory))
    }

    func beginRecovery(_ task: Task<Void, Never>, in tabID: UUID) {
        recoveryTasks[tabID] = task
        recovering.insert(tabID)
    }

    func endRecovery(in tabID: UUID) {
        recoveryTasks.removeValue(forKey: tabID)
        recovering.remove(tabID)
    }

    @discardableResult
    func advance(_ id: String) -> Int {
        generations[id, default: 0] += 1
        return generations[id, default: 0]
    }

    var hasWork: Bool { !writes.isEmpty || !recoveryTasks.isEmpty || !admissions.isEmpty }

    func hasAdmission(for id: String) -> Bool {
        !admissions.isEmpty && admissions.values.contains { $0.edit.ids.contains(id) }
    }

    func advanceAcceptedCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        for entry in admissions.values { entry.edit.advance(id, updating: update) }
    }

    /// Correct a single queued star/color request in its original position.
    /// Tag toggles always keep their place since each depends on the previous result.
    func correct(_ edit: PendingMetadataEdit) -> Task<Void, Never>? {
        guard let value = edit.value, value.tag == nil, edit.ids.count == 1,
              let entry = admissions.values.first(where: {
                  !$0.edit.started && $0.edit.lease === edit.lease && $0.edit.mode == edit.mode
                      && $0.edit.captures == edit.captures && $0.edit.policy == edit.policy && $0.edit.order == edit.order
                      && $0.edit.value?.changesSameField(as: value) == true
              }) else { return nil }
        entry.edit.value = value
        return entry.task
    }

    /// Register before the first suspension, including any tag read or preflight.
    /// Only overlapping admissions depend on one another. The fast path for
    /// corrections already owned by a mark writer remains synchronous.
    func enqueue(
        _ edit: PendingMetadataEdit, perform: @escaping @MainActor () async -> Void,
        finished: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never> {
        let token = UUID()
        let predecessors = admissions.values.filter { !$0.edit.ids.isDisjoint(with: edit.ids) }.map(\.task)
        let task = Task {
            defer {
                admissions[token] = nil
                for id in edit.ids where !hasAdmission(for: id) { finished(id) }
            }
            for predecessor in predecessors { await predecessor.value }
            while let write = edit.ids.lazy.compactMap({ self.writes[$0] }).first { await write.value }
            edit.started = true
            await perform()
        }
        admissions[token] = (edit, task)
        return task
    }

    func hasAdmission(for ids: Set<String>) -> Bool {
        admissions.values.contains { !$0.edit.ids.isDisjoint(with: ids) }
    }

    func drainAdmissions(for ids: Set<String>) async {
        while let entry = admissions.values.first(where: { !$0.edit.ids.isDisjoint(with: ids) }) {
            await entry.task.value
        }
    }

    func drainWrites() async {
        while hasWork {
            if let recovery = recoveryTasks.values.first { await recovery.value }
            else if let entry = admissions.values.first { await entry.task.value }
            else if let write = writes.values.first { await write.value }
        }
    }

    func drainAutosaves(for ids: [String], finish: (String) -> Void) async {
        let targets = Set(ids)
        while !Task.isCancelled {
            if hasAdmission(for: targets) { await drainAdmissions(for: targets) }
            for id in ids { finish(id) }
            guard let write = ids.lazy.compactMap({ self.writes[$0] }).first else { return }
            await write.value
        }
    }

    func schedule(
        _ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?, drafts: MetadataDraftStore,
        marks: ReviewMarksEntry, cancel: () -> Void, begin: (String) -> ReviewHistoryAction,
        save: @escaping @MainActor () -> Void
    ) {
        let id = capture.id
        guard let draft = drafts.session(for: id).draft, draft.isDirty, draft.invalidKeywordInput == nil,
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

    func beginExchange() -> MetadataExchange {
        let exchange = MetadataExchange()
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
