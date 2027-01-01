import Foundation
import FrameReviewCore

struct ServerHistoryOrigin {
    let archive: String
    var path: [String]
    let base: [String]
}

extension RemoteResult {
    var hasUndoTargets: Bool { (!photos.isEmpty || (copy != nil && !saved.isEmpty)) && uncertain == nil }
}

extension ServerReview {
    /// A receipt is a reversible edit on the host. The order and Light Table
    /// groups live on the Mac. Reserve the position of both at command time.
    struct SubmittedStep {
        let action: ReviewHistoryAction
        let generation: UInt64
    }

    func beginHistoryStep(_ command: History, job: UUID, keys: [String], name: String) -> UUID? {
        let step: ReviewHistoryAction
        let previous: UUID?
        if command == .edit {
            step = historyStore.begin(name, leases: [], targets: Set(keys), id: job)
            step.serverOrigin = historyOrigin
            previous = nil
        } else {
            guard let current = historyStore.next(command == .undo ? .undo : .redo) else { return nil }
            step = current
            if let receipt = current.effect?.serverReceipt { previous = receipt }
            else if command == .undo, historyStore.serverSteps[current.id]?.action === current {
                // Reserve Undo against this job. A failed edit must never
                // turn it into an Undo of the next older photograph.
                previous = current.id
            } else { return nil }
        }
        historyStore.serverSteps[job] = SubmittedStep(action: step, generation: historyStore.generation)
        return previous
    }

    func abandonHistoryStep(_ job: UUID) {
        if let step = historyStore.serverSteps.removeValue(forKey: job), !step.action.settled {
            historyStore.finish(step.action, with: nil)
        }
    }

    func finishHistoryStep(_ result: RemoteResult, command: History) {
        let job = result.job
        guard !result.saved.isEmpty, result.hasUndoTargets else {
            abandonHistoryStep(job)
            if !result.saved.isEmpty, command == .edit { historyStore.discardRedo() }
            return
        }
        if let archive = historyArchive, command != .edit || result.copy?.kind == .restore {
            historyStore.restorationJobs[archive, default: []].append(job)
        }
        let issued = historyStore.serverSteps.removeValue(forKey: job)
        // After relaunch the receipt can be the first action in this session.
        let step = issued?.action ?? historyStore.begin(result.copy?.kind.title ?? "metadata edit", leases: [], targets: [], id: job)
        if step.serverOrigin == nil { step.serverOrigin = historyOrigin }
        if let opened = result.folder?.opened { step.serverOrigin?.path = opened }
        let generation = issued?.generation ?? historyStore.generation
        let nested = result.photos.values.contains { !$0.relativeFolder.isEmpty }
        let effect = ReviewHistoryEffect.serverEdit(job, needsSubfolders: nested, files: result.copy?.kind)
        if step.settled {
            step.effect = effect
            historyStore.complete(step, direction: command == .undo ? .undo : .redo, started: generation)
        } else {
            historyStore.finish(step, with: effect)
            if command == .undo { historyStore.complete(step, direction: .undo, started: generation) }
        }
    }

    func replayProblem(_ step: ReviewHistoryAction) -> String? {
        guard let origin = step.serverOrigin, origin.archive == historyArchive, connected else {
            return "Reconnect to the original server account and archive to continue."
        }
        guard writable else { return "Write access to the original archive is required." }
        guard unresolved == nil, pending == nil || !commands.isEmpty else {
            return "Check the previous server save before continuing."
        }
        guard !loading, !dirty, !renderingPrint,
              !unfinishedEdits.contains(where: { !$0.keys.isDisjoint(with: step.targets) }),
              !commands.contains(where: { $0.action != .edit }) else {
            return "Finish the pending work on the server first."
        }
        if case .serverEdit(_, true, _) = step.effect,
           !(origin.path == path ? tab.includesSubfolders : includesSubfolders(at: origin.path)) {
            return "Turn on Include Subfolders to reach the photos in this edit."
        }
        return nil
    }

    func history(_ command: History) {
        guard command != .edit else { return }
        workspace?.runReviewHistory(command == .undo ? .undo : .redo)
    }
}
