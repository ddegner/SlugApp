import Foundation
import FrameReviewCore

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
            previous = nil
        } else {
            guard let current = historyStore.next(command == .undo ? .undo : .redo) else { return nil }
            step = current
            if case .serverEdit(let receipt, _, _) = current.effect { previous = receipt }
            else if command == .undo, submittedSteps[current.id]?.action === current {
                // Reserve Undo against this job. A failed edit must never
                // turn it into an Undo of the next older photograph.
                previous = current.id
            } else { return nil }
        }
        submittedSteps[job] = SubmittedStep(action: step, generation: historyStore.generation)
        return previous
    }

    func abandonHistoryStep(_ job: UUID) {
        if let step = submittedSteps.removeValue(forKey: job), !step.action.settled {
            historyStore.finish(step.action, with: nil)
        }
    }

    func finishHistoryStep(_ result: RemoteResult, command: History) {
        let job = result.job
        guard !result.saved.isEmpty, result.hasUndoTargets else {
            if command != .edit, !result.failures.isEmpty, let step = submittedSteps[job] {
                historyStore.discardFailedReplay(step.action)
            }
            abandonHistoryStep(job)
            if !result.saved.isEmpty, command == .edit { historyStore.discardRedo() }
            return
        }
        if command != .edit || result.copy?.kind == .restore { restorationJobs.append(job) }
        let issued = submittedSteps.removeValue(forKey: job)
        // After relaunch the receipt can be the first action in this session.
        let step = issued?.action ?? historyStore.begin(result.copy?.kind.title ?? "metadata edit", leases: [], targets: [], id: job)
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

    func canReplay(_ step: ReviewHistoryAction) -> Bool {
        guard canStartCommand, !dirty, !commands.contains(where: { $0.action != .edit }), workspace?.serverReview === self else { return false }
        switch step.effect {
        case .serverEdit(_, let nested, let files):
            return canEdit && (!nested || tab.includesSubfolders) && (files.map(supportsFileJob) ?? true)
        case .arrangement, .surveyRows, .templateLoad: return true
        case nil: return !step.settled && (submittedSteps[step.id] == nil || canEdit)
        default: return false
        }
    }

    func history(_ command: History) {
        let direction: ReviewHistoryDirection = command == .undo ? .undo : .redo
        guard command != .edit, let workspace, let step = historyStore.next(direction), canReplay(step) else { return }
        if step.effect?.serverReceipt != nil || submittedSteps[step.id]?.action === step {
            enqueue(command, patch: XMPPatch(), keys: [])
            return
        }
        let start = historyStore.generation
        historyStore.replaying = step
        layoutReplay = Task { [weak self, historyStore] in
            defer {
                historyStore.replaying = nil
                self?.layoutReplay = nil
            }
            guard await step.result(), let self, workspace.serverReview === self,
                  historyStore === self.historyStore, let effect = step.effect else { return }
            do {
                switch effect {
                case .arrangement(let change):
                    guard change.folder == tab.arrangementFolderIdentity else { return }
                    try await workspace.replayHistoryArrangement(change, direction: direction)
                    change.surveyRows?.apply(direction)
                case .templateLoad(let change):
                    if let problem = change.problem(in: workspace.batchEditor, direction: direction) {
                        message = problem
                        return
                    }
                    change.apply(direction, to: workspace.batchEditor)
                case .surveyRows(let change):
                    change.apply(direction)
                default: return
                }
                historyStore.complete(step, direction: direction, started: start)
            } catch {
                message = "Couldn’t restore the arrangement. \(error.localizedDescription)"
            }
        }
    }
}
