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

@MainActor @Observable
final class MetadataSaveCoordinator {
    @ObservationIgnored var generations: [String: Int] = [:]
    @ObservationIgnored var writes: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var tagLookups: [UUID: (ids: Set<String>, task: Task<Void, Never>)] = [:]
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

    var hasWork: Bool { !writes.isEmpty || !recoveryTasks.isEmpty || !tagLookups.isEmpty }

    func drainWrites() async {
        while let recovery = recoveryTasks.values.first { await recovery.value }
        while let lookup = tagLookups.values.first { await lookup.task.value }
        while let write = writes.values.first { await write.value }
    }

    func drainAutosaves(for ids: [String], finish: (String) -> Void) async {
        while !Task.isCancelled {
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
