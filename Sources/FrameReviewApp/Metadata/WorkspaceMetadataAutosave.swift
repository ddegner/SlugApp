import Foundation
import FrameReviewCore

@MainActor
final class MetadataAutosave {
    let tab: ReviewTab
    let lease: FolderLease
    var capture: PhotoCapture
    let surfaceMode: ReviewMode
    var history: ReviewHistoryAction?
    private(set) var timer: Task<Void, Never>?

    init(capture: PhotoCapture, tab: ReviewTab, surfaceMode: ReviewMode, history: ReviewHistoryAction) {
        self.capture = capture
        self.tab = tab
        lease = tab.lease
        self.surfaceMode = surfaceMode
        self.history = history
    }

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

    func matches(_ current: PhotoCapture) -> Bool {
        Self.matches(capture, current)
    }

    static func matches(_ original: PhotoCapture, _ current: PhotoCapture) -> Bool {
        guard !current.hasAmbiguousCompanions, current.id == original.id, current.sidecar == original.sidecar else { return false }
        return current == original
            || Set(current.files.filter { $0.kind != .xmp }) == Set(original.files.filter { $0.kind != .xmp })
    }
}

extension Workspace {
    func updateInspectorMetadata(
        _ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?, edit: (inout XMPMetadata) -> Void
    ) {
        guard let capture = editableInspectorCapture(capture, in: tab) else { return }
        updateMetadata(capture, edit: edit)
        scheduleMetadataAutosave(capture, in: tab, surfaceMode: surfaceMode)
    }

    @discardableResult
    func updateInspectorKeywords(_ input: String, in capture: PhotoCapture, tab: ReviewTab, surfaceMode: ReviewMode?) -> [String]? {
        guard let capture = editableInspectorCapture(capture, in: tab), var draft = inspectorDraft(for: capture) else { return nil }
        let values = FlatKeywordInput.parseEditorText(input)
        if let values {
            draft.value.keywords = values
            draft.invalidKeywordInput = nil
        } else {
            draft.invalidKeywordInput = input
        }
        setMetadataDraft(draft, for: capture.id)
        scheduleMetadataAutosave(capture, in: tab, surfaceMode: surfaceMode)
        return values
    }

    func editableInspectorCapture(_ capture: PhotoCapture, in tab: ReviewTab) -> PhotoCapture? {
        guard !isQuitting, activeTab === tab, let current = focusedCapture, MetadataAutosave.matches(capture, current),
              editorialPastes[capture.id] == nil,
              !pendingTrashCaptureIDs.contains(current.id), !trashingPhotoIDs.contains(current.id),
              canWriteMetadata(for: current, in: tab) else { return nil }
        return current
    }

    private func scheduleMetadataAutosave(_ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?) {
        let id = capture.id
        guard let draft = draftStore.session(for: id).draft, draft.isDirty, draft.invalidKeywordInput == nil,
              marksStore.entry(for: id).error == nil else {
            if marksStore.entry(for: id).isPending {
                draftStore.autosaves[id]?.stopTimer()
            } else {
                cancelMetadataAutosave(for: id)
            }
            return
        }
        let request: MetadataAutosave
        if let scheduled = draftStore.autosaves[id], scheduled.tab === tab, scheduled.lease === tab.lease, scheduled.history != nil,
           scheduled.matches(capture) {
            request = scheduled
        } else {
            cancelMetadataAutosave(for: id)
            let name = draft.value.caption == draft.baseline.caption ? "metadata edit" : "caption edit"
            let history = beginReviewAction(name, leases: [tab.lease], targets: [id])
            request = MetadataAutosave(capture: capture, tab: tab, surfaceMode: surfaceMode ?? tab.mode, history: history)
            draftStore.setAutosave(request, for: id)
        }
        request.schedule(on: draftStore.clock) { [weak self, weak request] in
            guard let self, let request, draftStore.autosaves[id] === request else { return }
            finishMetadataAutosave(for: id)
        }
    }

    func hasScheduledMetadataAutosave(for capture: PhotoCapture) -> Bool {
        draftStore.session(for: capture.id).hasScheduledAutosave
            && draftStore.autosaves[capture.id]?.matches(capture) == true
    }

    func cancelMetadataAutosave(for id: String) {
        guard let request = draftStore.removeAutosave(for: id) else { return }
        request.stopTimer()
        if let history = request.history { reviewUndoHistory.finish(history, with: nil) }
    }

    func takeMetadataAutosaveHistory(for capture: PhotoCapture, in tab: ReviewTab) -> ReviewHistoryAction? {
        guard let request = draftStore.autosaves[capture.id], let history = request.history else { return nil }
        guard request.tab === tab, request.lease === tab.lease, request.matches(capture) else {
            cancelMetadataAutosave(for: capture.id)
            return nil
        }
        request.stopTimer()
        request.history = nil
        reviewUndoHistory.orderAutosaveAfterOverlappingWrites(history)
        return history
    }

    func finishMetadataAutosave(for id: String, in tabID: UUID? = nil) {
        guard let request = draftStore.autosaves[id], tabID == nil || request.tab.id == tabID else { return }
        request.stopTimer()
        if let history = request.history { reviewUndoHistory.orderAutosaveAfterOverlappingWrites(history) }
        guard !marksStore.entry(for: id).isPending else { return }
        guard let draft = draftStore.session(for: id).draft, draft.isDirty, draft.invalidKeywordInput == nil,
              marksStore.entry(for: id).error == nil, editorialPastes[id] == nil else {
            cancelMetadataAutosave(for: id)
            return
        }
        let tab = request.tab
        guard request.lease === tab.lease, let capture = tab.byID[id], request.matches(capture),
              draft.source == capture.primary else {
            failMetadataAutosave(request, reason: XMPStoreError.sourceChanged.localizedDescription)
            return
        }
        guard canWriteMetadata(for: capture, in: tab) else {
            let reason = sidecarWriteProblem(for: capture) ?? transferBlock(for: capture)
                ?? (tab.isDriveDisconnected ? "The photo’s drive is disconnected." : "The folder is no longer writable.")
            failMetadataAutosave(request, reason: reason)
            return
        }
        saveMetadata(capture, in: tab, surfaceMode: request.surfaceMode)
    }

    private func failMetadataAutosave(_ request: MetadataAutosave, reason: String) {
        cancelMetadataAutosave(for: request.capture.id)
        marksStore.setError(reason, for: request.capture.id)
        reportMetadataSaveIssue(reason, at: request.capture.sidecar)
    }

    func resumeMetadataAutosave(afterWriteTo id: String) {
        guard let request = draftStore.autosaves[id] else { return }
        let session = draftStore.session(for: id)
        if !session.isDirty || session.invalidKeywordInput != nil || marksStore.entry(for: id).error != nil {
            cancelMetadataAutosave(for: id)
        } else if request.timer == nil {
            finishMetadataAutosave(for: id)
        }
    }

    func finishMetadataAutosaves(in tab: ReviewTab) {
        for (id, request) in draftStore.autosaves where request.tab === tab {
            finishMetadataAutosave(for: id)
        }
    }

    func finishMetadataAutosavesLeavingFocus() {
        let id = focusedCapture?.id
        for (captureID, request) in draftStore.autosaves where captureID != id || request.tab !== activeTab {
            finishMetadataAutosave(for: captureID)
        }
    }

    func flushMetadataAutosaves(for captures: [PhotoCapture]) async throws {
        await drainMetadataAutosaves(for: captures.map(\.id))
        try Task.checkCancellation()
        for capture in captures {
            if let reason = marksStore.entry(for: capture.id).error {
                throw HandoffAdmissionError(reason: "\(capture.filename). \(reason)")
            }
            if draftStore.session(for: capture.id).draft?.invalidKeywordInput != nil {
                throw HandoffAdmissionError(reason: "\(capture.filename). Check keyword quotes in Details.")
            }
        }
    }

    func drainMetadataAutosaves() async {
        await drainMetadataAutosaves(for: Array(draftStore.autosaves.keys))
    }

    private func drainMetadataAutosaves(for ids: [String]) async {
        while !Task.isCancelled {
            for id in ids { finishMetadataAutosave(for: id) }
            guard let write = ids.lazy.compactMap({ self.focusedMetadataWrites[$0] }).first else { return }
            await write.value
        }
    }
}
