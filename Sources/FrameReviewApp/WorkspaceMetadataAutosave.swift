import Foundation
import FrameReviewCore

@MainActor
final class MetadataAutosave {
    let tab: ReviewTab
    let lease: FolderLease
    var capture: PhotoCapture
    let surfaceMode: ReviewMode
    var timer: Task<Void, Never>?

    init(capture: PhotoCapture, tab: ReviewTab, surfaceMode: ReviewMode) {
        self.capture = capture
        self.tab = tab
        lease = tab.lease
        self.surfaceMode = surfaceMode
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
        guard !isQuitting, activeTab === tab, let current = tab.focused, MetadataAutosave.matches(capture, current),
              editorialPastes[capture.id] == nil, canWriteMetadata(for: current, in: tab) else { return nil }
        return current
    }

    private func scheduleMetadataAutosave(_ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?) {
        let id = capture.id
        guard drafts[id]?.isDirty == true, drafts[id]?.invalidKeywordInput == nil, metadataErrors[id] == nil else {
            if metadataPending.contains(id) {
                metadataAutosaves[id]?.timer?.cancel()
                metadataAutosaves[id]?.timer = nil
            } else {
                cancelMetadataAutosave(for: id)
            }
            return
        }
        let request: MetadataAutosave
        if let scheduled = metadataAutosaves[id], scheduled.tab === tab, scheduled.lease === tab.lease,
           scheduled.matches(capture) {
            request = scheduled
            request.timer?.cancel()
        } else {
            cancelMetadataAutosave(for: id)
            request = MetadataAutosave(capture: capture, tab: tab, surfaceMode: surfaceMode ?? tab.mode)
            metadataAutosaves[id] = request
        }
        request.timer = Task { [weak self, weak request] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard let self, let request, metadataAutosaves[id] === request, !Task.isCancelled else { return }
            finishMetadataAutosave(for: id)
        }
    }

    func hasScheduledMetadataAutosave(for capture: PhotoCapture) -> Bool {
        metadataAutosaves[capture.id]?.matches(capture) == true
    }

    func cancelMetadataAutosave(for id: String) {
        metadataAutosaves.removeValue(forKey: id)?.timer?.cancel()
    }

    func finishMetadataAutosave(for id: String, in tabID: UUID? = nil) {
        guard let request = metadataAutosaves[id], tabID == nil || request.tab.id == tabID else { return }
        request.timer?.cancel()
        request.timer = nil
        guard !metadataPending.contains(id) else { return }
        guard let draft = drafts[id], draft.isDirty, draft.invalidKeywordInput == nil,
              metadataErrors[id] == nil, editorialPastes[id] == nil else {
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
        metadataErrors[request.capture.id] = reason
        reportMetadataSaveIssue(reason, at: request.capture.sidecar)
    }

    func resumeMetadataAutosave(afterWriteTo id: String) {
        guard let request = metadataAutosaves[id] else { return }
        if drafts[id]?.isDirty != true || drafts[id]?.invalidKeywordInput != nil || metadataErrors[id] != nil {
            cancelMetadataAutosave(for: id)
        } else if request.timer == nil {
            finishMetadataAutosave(for: id)
        }
    }

    func finishMetadataAutosaves(in tab: ReviewTab) {
        for (id, request) in Array(metadataAutosaves) where request.tab === tab {
            finishMetadataAutosave(for: id)
        }
    }

    func finishMetadataAutosavesLeavingFocus() {
        let id = focusedCapture?.id
        for (captureID, request) in Array(metadataAutosaves) where captureID != id || request.tab !== activeTab {
            finishMetadataAutosave(for: captureID)
        }
    }

    func flushMetadataAutosaves(for captures: [PhotoCapture]) async throws {
        await drainMetadataAutosaves(for: captures.map(\.id))
        try Task.checkCancellation()
        for capture in captures {
            if let reason = metadataErrors[capture.id] {
                throw HandoffAdmissionError(reason: "\(capture.filename). \(reason)")
            }
            if drafts[capture.id]?.invalidKeywordInput != nil {
                throw HandoffAdmissionError(reason: "\(capture.filename). Check keyword quotes in Details.")
            }
        }
    }

    func drainMetadataAutosaves() async {
        await drainMetadataAutosaves(for: Array(metadataAutosaves.keys))
    }

    private func drainMetadataAutosaves(for ids: [String]) async {
        while !Task.isCancelled {
            for id in ids { finishMetadataAutosave(for: id) }
            guard let write = ids.lazy.compactMap({ self.focusedMetadataWrites[$0] }).first else { return }
            await write.value
        }
    }
}
