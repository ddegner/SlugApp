import FrameReviewCore
import Foundation

/// Both sources get the same frozen targets from ReviewTab. The source chooses
/// where to execute an edit, and the workspace presents the photographer's intent.
@MainActor
protocol ReviewPhotoSource: AnyObject {
    func markProblem(for capture: PhotoCapture, in tab: ReviewTab) -> String?
    func submitReviewMark(_ value: ReviewMarkValue?, visible: ReviewMarkValue, targets: [PhotoCapture],
                          tab: ReviewTab, mode: ReviewMode, clearingFolder: Bool) -> Task<Void, Never>?
}

extension Workspace: ReviewPhotoSource {
    func photoSource(for tab: ReviewTab) -> (any ReviewPhotoSource)? {
        guard tab.isRemote else { return self }
        return serverReview?.tab === tab ? serverReview : nil
    }
}

extension ServerReview: ReviewPhotoSource {
    func markProblem(for capture: PhotoCapture, in tab: ReviewTab) -> String? {
        guard self.tab === tab, canEdit, !draftBlocked, rows[capture.id] != nil else {
            return "Connect to a writable server and resolve any pending edit."
        }
        if capture.hasAmbiguousCompanions { return "Check ambiguous companion files." }
        return fields[capture.id]?.problem
    }

    func submitReviewMark(_ value: ReviewMarkValue?, visible: ReviewMarkValue, targets: [PhotoCapture],
                          tab: ReviewTab, mode: ReviewMode, clearingFolder: Bool) -> Task<Void, Never>? {
        guard let workspace, self.tab === tab, let first = targets.first,
              targets.allSatisfy({ tab.byID[$0.id] == $0 }) else { return nil }
        let inspecting = targets.count == 1 && workspace.activeTab === tab && !tab.usesThumbnailSelection(in: mode)
            && tab.focused(in: mode)?.id == first.id
        let holdFrame = inspecting && !clearingFolder && !workspace.preferences.autoAdvance
        if dirty, workspace.deferPhotoCommand(retaining: targets, in: tab,
            when: !draft.isPaste || workspace.markChangesSelection(visible, targets: targets, in: tab, mode: mode,
                                                                  inspecting: inspecting, holdFrame: holdFrame),
            resume: { [weak workspace, weak tab] current in
            guard let workspace, let tab else { return }
            workspace.registerReviewMark(value, for: current, in: tab, mode: mode, clearingFolder: clearingFolder)
        }) { return nil }
        let job = UUID()
        let task = enqueue(value == nil ? .toggleTag : .mark(visible), keys: targets.map(\.id), job: job)
        if task != nil {
            workspace.presentMark(visible, command: job, targets: targets, tab: tab, mode: mode,
                                  clearingFolder: clearingFolder, inspecting: inspecting,
                                  holdFrame: holdFrame)
        }
        return task
    }
}
