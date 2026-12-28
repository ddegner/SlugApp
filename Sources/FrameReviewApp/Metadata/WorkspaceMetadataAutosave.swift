import Foundation
import FrameReviewCore

/// Both local and remote Details edits use the same quiet interval.
@MainActor
final class MetadataAutosaveTimer {
    private var timer: Task<Void, Never>?

    func schedule(on clock: ReviewDebounceClock, save: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = Task {
            do { try await clock.sleep(.milliseconds(450)) } catch { return }
            guard !Task.isCancelled else { return }
            save()
        }
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }
}

@MainActor
final class MetadataAutosave {
    let tab: ReviewTab
    let lease: FolderLease
    var capture: PhotoCapture
    let surfaceMode: ReviewMode
    let history: ReviewHistoryAction
    /// Ordered provisional drop barriers that froze this autosave at admission.
    /// While non-empty, newer typing splits into a new `MetadataAutosave` with a later Undo slot.
    fileprivate var frozenBarrierOrder: [UUID] = []
    fileprivate var submitted = false
    fileprivate var finishing = false
    private let timer = MetadataAutosaveTimer()

    var isFrozen: Bool { !frozenBarrierOrder.isEmpty }
    var earliestFrozenBarrierID: UUID? { frozenBarrierOrder.first }

    func freeze(by barrierID: UUID) {
        if !frozenBarrierOrder.contains(barrierID) { frozenBarrierOrder.append(barrierID) }
    }

    func unfreeze(by barrierID: UUID) {
        frozenBarrierOrder.removeAll { $0 == barrierID }
    }

    init(capture: PhotoCapture, tab: ReviewTab, surfaceMode: ReviewMode, history: ReviewHistoryAction) {
        self.capture = capture
        self.tab = tab
        lease = tab.lease
        self.surfaceMode = surfaceMode
        self.history = history
    }

    func schedule(on clock: ReviewDebounceClock, save: @escaping @MainActor () -> Void) {
        timer.schedule(on: clock, save: save)
    }

    func stopTimer() { timer.stopTimer() }

    func matches(_ current: PhotoCapture) -> Bool {
        capture.matchesEditTarget(current)
    }
}

extension Workspace {
    func updateInspectorMetadata(
        _ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?, edit: (inout XMPMetadata) -> Void
    ) {
        guard let capture = editableInspectorCapture(capture, in: tab, surfaceMode: surfaceMode) else { return }
        updateMetadata(capture, edit: edit)
        scheduleMetadataAutosave(capture, in: tab, surfaceMode: surfaceMode)
    }

    @discardableResult
    func updateInspectorKeywords(_ input: String, in capture: PhotoCapture, tab: ReviewTab, surfaceMode: ReviewMode?) -> [String]? {
        guard let capture = editableInspectorCapture(capture, in: tab, surfaceMode: surfaceMode),
              var draft = inspectorDraft(for: capture) else { return nil }
        let values = FlatKeywordInput.parseEditorText(input)
        if let values {
            draft.value.keywords = values
            draft.invalidKeywordInput = nil
        } else {
            draft.invalidKeywordInput = input
        }
        draftStore.recordEdits(draft, for: capture.id)
        scheduleMetadataAutosave(capture, in: tab, surfaceMode: surfaceMode)
        return values
    }

    func editableInspectorCapture(_ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode? = nil) -> PhotoCapture? {
        guard !isQuitting, activeTab === tab, let current = tab.editingTarget(in: surfaceMode ?? activeReviewMode).photo,
              capture.matchesEditTarget(current),
              editorialPastes[capture.id] == nil,
              canWriteMetadata(for: current, in: tab) else { return nil }
        return current
    }

    func scheduleMetadataAutosave(_ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?) {
        let id = capture.id
        let session = draftStore.session(for: id)
        guard !session.unsent.isEmpty, session.invalidKeywordInput == nil else {
            cancelMetadataAutosave(for: id)
            return
        }
        let request: MetadataAutosave
        if let scheduled = draftStore.autosaves[id], scheduled.tab === tab, scheduled.lease === tab.lease,
           scheduled.matches(capture), !scheduled.isFrozen, !scheduled.submitted {
            request = scheduled
        } else {
            if let existing = draftStore.autosaves[id], existing.isFrozen {
                // Keep the frozen pre-drop autosave's Undo identity intact for the drop barrier;
                // detach it from the live slot so post-drop typing gets a fresh later Undo slot.
                existing.stopTimer()
                _ = draftStore.removeAutosave(for: id)
            } else {
                cancelMetadataAutosave(for: id)
            }
            let name = session.unsent[.metadata(.caption)] == nil ? "metadata edit" : "caption edit"
            let history = beginReviewAction(name, leases: [tab.lease], targets: [id])
            request = MetadataAutosave(capture: capture, tab: tab, surfaceMode: surfaceMode ?? tab.mode, history: history)
            draftStore.setAutosave(request, for: id)
        }
        request.schedule(on: draftStore.clock) { [weak self, weak request] in
            guard let self, let request, draftStore.autosaves[request.capture.id] === request else { return }
            finishMetadataAutosave(for: request.capture.id)
        }
    }

    func hasScheduledMetadataAutosave(for capture: PhotoCapture) -> Bool {
        draftStore.hasScheduledAutosave(for: capture.id)
            && draftStore.autosaves[capture.id]?.matches(capture) == true
    }

    func cancelMetadataAutosave(for id: String) {
        guard let request = draftStore.removeAutosave(for: id) else { return }
        request.stopTimer()
        // If frozen by a provisional drop, the drop's snapshot owns `request.history` until narrowing settles it.
        if !request.isFrozen && !request.submitted {
            reviewUndoHistory.finish(request.history, with: nil)
        }
    }

    func takeMetadataAutosaveHistory(for capture: PhotoCapture, in tab: ReviewTab) -> ReviewHistoryAction? {
        guard let request = draftStore.removeAutosave(for: capture.id) else { return nil }
        request.stopTimer()
        guard !request.submitted, request.tab === tab, request.lease === tab.lease, request.matches(capture) else {
            if !request.isFrozen && !request.submitted {
                reviewUndoHistory.finish(request.history, with: nil)
            }
            return nil
        }
        request.submitted = true
        return request.history
    }

    func finishMetadataAutosave(for id: String, in tabID: UUID? = nil, aheadOfBarrier: UUID? = nil) {
        guard let request = draftStore.autosaves[id], !request.finishing, !request.submitted,
              tabID == nil || request.tab.id == tabID else { return }
        request.finishing = true
        defer { request.finishing = false }
        let session = draftStore.session(for: id)
        guard let draft = session.draft, !session.unsent.isEmpty,
              draft.invalidKeywordInput == nil, editorialPastes[id] == nil else {
            cancelMetadataAutosave(for: id)
            return
        }
        let tab = request.tab
        guard request.lease === tab.lease, let capture = tab.byID[id], request.matches(capture),
              draft.matches(capture) else {
            failMetadataAutosave(request, reason: XMPStoreError.sourceChanged.localizedDescription)
            return
        }
        if let reason = metadataWriteProblem(for: capture, in: tab, finishingAcceptedEdit: true) {
            failMetadataAutosave(request, reason: reason)
            return
        }
        let targetBarrier = aheadOfBarrier ?? request.earliestFrozenBarrierID
        saveMetadata(capture, in: tab, surfaceMode: request.surfaceMode, aheadOfBarrier: targetBarrier)
    }

    /// Freeze pre-existing pending autosaves at provisional drop admission so later typing
    /// cannot contaminate the pre-drop snapshot or be promoted ahead of the drop barrier,
    /// while unrelated same-name photos remain unflushed if narrowing excludes them.
    func freezeProvisionalAutosaves(
        for ids: Set<String>, barrierID: UUID
    ) -> [String: MetadataSaveCoordinator.ProvisionalAutosaveSnapshot] {
        var frozen: [String: MetadataSaveCoordinator.ProvisionalAutosaveSnapshot] = [:]
        for id in ids {
            guard let request = draftStore.autosaves[id], !request.submitted,
                  let session = draftStore.existingSession(for: id),
                  let draft = session.draft, !session.unsent.isEmpty,
                  draft.invalidKeywordInput == nil, editorialPastes[id] == nil
            else { continue }
            request.freeze(by: barrierID)
            frozen[id] = .init(
                captureID: id,
                request: request,
                edits: session.unsent,
                draft: draft,
                policy: preferences.metadataWriteMode,
                readOrder: preferences.metadataReadOrder
            )
        }
        return frozen
    }

    func releaseProvisionalAutosave(
        _ snapshot: MetadataSaveCoordinator.ProvisionalAutosaveSnapshot, barrierID: UUID
    ) {
        let request = snapshot.request
        request.unfreeze(by: barrierID)
        // If this request was detached by newer post-drop typing (or reverted to clean) and
        // is no longer referenced by any provisional barrier or submitted write, retire its unused Undo slot.
        if !request.isFrozen && !request.submitted && draftStore.autosaves[snapshot.captureID] !== request {
            request.stopTimer()
            reviewUndoHistory.finish(request.history, with: nil)
        }
    }

    func submitFrozenProvisionalAutosave(
        _ snapshot: MetadataSaveCoordinator.ProvisionalAutosaveSnapshot, aheadOfBarrier barrierID: UUID
    ) {
        let request = snapshot.request
        request.unfreeze(by: barrierID)
        guard !request.submitted, !request.finishing else { return }
        request.finishing = true
        defer { request.finishing = false }
        request.stopTimer()
        let id = snapshot.captureID
        if draftStore.autosaves[id] === request {
            _ = draftStore.removeAutosave(for: id)
        }
        let tab = request.tab
        guard request.lease === tab.lease, let capture = tab.byID[id], request.matches(capture),
              snapshot.draft.matches(capture) else {
            request.submitted = true
            reviewUndoHistory.finish(request.history, with: nil)
            metadataSaves.recordRejectedEdit(snapshot.edits.patch, for: request.capture,
                                             policy: snapshot.policy,
                                             reason: XMPStoreError.sourceChanged.localizedDescription, marks: marksStore)
            reportMetadataSaveIssue(XMPStoreError.sourceChanged.localizedDescription, at: request.capture.sidecar)
            return
        }
        if let reason = metadataWriteProblem(for: capture, in: tab, finishingAcceptedEdit: true) {
            request.submitted = true
            reviewUndoHistory.finish(request.history, with: nil)
            metadataSaves.recordRejectedEdit(snapshot.edits.patch, for: capture,
                                             policy: snapshot.policy, reason: reason, marks: marksStore)
            reportMetadataSaveIssue(reason, at: capture.sidecar)
            return
        }
        request.submitted = true
        submitFrozenInspectorSave(
            capture, in: tab, surfaceMode: request.surfaceMode,
            draft: snapshot.draft, edits: snapshot.edits, history: request.history,
            policy: snapshot.policy, readOrder: snapshot.readOrder, aheadOfBarrier: barrierID
        )
    }

    private func failMetadataAutosave(_ request: MetadataAutosave, reason: String) {
        request.submitted = true
        if draftStore.autosaves[request.capture.id] === request {
            _ = draftStore.removeAutosave(for: request.capture.id)
        }
        request.stopTimer()
        reviewUndoHistory.finish(request.history, with: nil)
        let id = request.capture.id
        metadataSaves.recordRejectedEdit(draftStore.session(for: id).unsent.patch, for: request.capture,
                                         policy: preferences.metadataWriteMode, reason: reason, marks: marksStore)
        reportMetadataSaveIssue(reason, at: request.capture.sidecar)
    }

    /// Decide in the model whether an inspector lifecycle callback represents a genuine
    /// departure from the active editing target or merely a SwiftUI view rebuild/layout pass.
    /// Keeping typing pending across view recreation avoids premature saves and Undo splits.
    func finishMetadataAutosaveIfDeparting(
        for id: String,
        in tabID: UUID,
        surfaceMode: ReviewMode? = nil,
        detailsVisible: Bool
    ) {
        guard let request = draftStore.autosaves[id], request.tab.id == tabID else { return }
        let mode = surfaceMode ?? request.surfaceMode
        let window: ReviewWindow = mode == .grid ? .contactSheet : .preview
        let sameActiveTarget = !isQuitting
            && detailsVisible
            && batchEditor.window != window
            && selectionMetadataScope(in: mode) == nil
            && editorialPastes[id] == nil
            && activeTab?.id == tabID
            && activeTab?.canReviewPhotos == true
            && activeTab?.editingTarget(in: mode).photo?.id == id
        if sameActiveTarget { return }
        finishMetadataAutosave(for: id, in: tabID)
    }

    func finishMetadataAutosavesForHiddenDetails(in role: ReviewWindow) {
        for (id, request) in draftStore.autosaves {
            let requestWindow: ReviewWindow = request.surfaceMode == .grid ? .contactSheet : .preview
            if requestWindow == role {
                finishMetadataAutosaveIfDeparting(
                    for: id, in: request.tab.id, surfaceMode: request.surfaceMode, detailsVisible: false
                )
            }
        }
    }

    func finishMetadataAutosaves(in tab: ReviewTab) {
        for (id, request) in draftStore.autosaves where request.tab === tab {
            finishMetadataAutosave(for: id)
        }
    }

    func finishMetadataAutosavesLeavingFocus() {
        guard !draftStore.autosaves.isEmpty else { return }
        let id = editingPhoto?.id
        for (captureID, request) in draftStore.autosaves where captureID != id || request.tab !== activeTab {
            finishMetadataAutosave(for: captureID)
        }
    }

    func drainMetadataAutosaves() async {
        await metadataSaves.drainAutosaves(for: Array(draftStore.autosaves.keys)) { self.finishMetadataAutosave(for: $0) }
    }
}
