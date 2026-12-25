import AppKit
import FrameReviewCore

@MainActor
final class EditorialClipboard {
    let sourceName: String
    let snapshot: EditorialMetadataSnapshot
    // A blank can repeat a deliberate clear only until the next Copy.
    fileprivate var appliedClears: Set<InspectorField> = []

    init(sourceName: String, snapshot: EditorialMetadataSnapshot) {
        self.sourceName = sourceName
        self.snapshot = snapshot
    }

    func initialChecks(_ remembered: Set<InspectorField>?) -> Set<InspectorField> {
        (remembered ?? []).filter {
            appliedClears.contains($0) || $0.selectionValue(in: snapshot.values)?.isPopulatedForPaste == true
        }
    }
}

@MainActor @Observable
final class SingleEditorialPaste {
    let tabID: UUID
    let origin: ReviewMode
    var capture: PhotoCapture
    var expectedSidecarVersion: XMPVersion
    var save: PendingMetadataEdit?
    let clipboard: EditorialClipboard
    let draft: EditorialMetadataDraft

    func canFollowMark(in store: ReviewMarksStore) -> Bool {
        save == nil && store.entry(for: capture.id).hasQueuedMark
    }

    init(tabID: UUID, capture: PhotoCapture, expectedSidecarVersion: XMPVersion,
         clipboard: EditorialClipboard, fields: Set<InspectorField> = [], origin: ReviewMode = .grid) {
        self.tabID = tabID
        self.origin = origin
        self.capture = capture
        self.expectedSidecarVersion = expectedSidecarVersion
        self.clipboard = clipboard
        draft = EditorialMetadataDraft(clipboard: clipboard, fields: fields)
    }
}

extension Workspace {
    func hasPendingEditorialPaste(for id: String) -> Bool {
        editorialPastes[id]?.draft.hasPendingChanges == true
    }

    func dismissEmptyPastesLeavingFocus() {
        guard !editorialPastes.isEmpty else { return }
        for (id, paste) in editorialPastes where !paste.draft.hasPendingChanges
            && (focusedCapture?.id != id || activeID != paste.tabID || selectionMetadataScope(in: activeReviewMode) != nil) {
            editorialPastes[id] = nil
        }
    }

    var canCopyEditorialMetadata: Bool {
        guard let capture = focusedCapture else { return false }
        return canCopyEditorialMetadata(from: capture)
    }

    func canCopyEditorialMetadata(from capture: PhotoCapture) -> Bool {
        guard !isQuitting, !hasReviewModal, let tab = activeTab, tab.canReviewPhotos,
              tab.byID[capture.id] == capture, !capture.hasAmbiguousCompanions,
              !marksStore.isWriting(capture.id), editorialPastes[capture.id] == nil else { return false }
        guard let draft = draftStore.draft(for: capture.id), draft.isDirty else { return true }
        return draft.source == capture.primary && draft.invalidKeywordInput == nil && marksStore.error(for: capture.id) == nil
            && sidecarWriteProblem(for: capture) == nil
    }

    var canPasteEditorialMetadata: Bool { canPasteEditorialMetadata(in: activeReviewMode) }

    func canPasteEditorialMetadata(in mode: ReviewMode) -> Bool {
        guard editorialClipboard != nil else { return false }
        let scope = selectionMetadataScope(in: mode)
        return canPasteEditorialMetadata(editingSelection: scope != nil,
                                         session: selectionMetadataSession(for: scope), surface: mode)
    }

    func canPasteEditorialMetadata(editingSelection: Bool, session: SelectionMetadataSession?, surface: ReviewMode? = nil) -> Bool {
        guard !isQuitting, !hasReviewModal, editorialCopyRequest == nil,
              editorialClipboard != nil, let tab = activeTab else { return false }
        if editingSelection {
            guard tab.canWrite else { return false }
            guard let session else { return true }
            return session.canStagePaste
        }
        let mode = surface ?? activeReviewMode
        guard let capture = tab.focused(in: mode), tab.markingTargets(in: mode).first == capture,
              canWriteMetadata(for: capture, in: tab),
              !marksStore.isWriting(capture.id), editorialPastes[capture.id] == nil,
              let draft = inspectorDraft(for: capture) else { return false }
        return !draft.isDirty
    }

    @discardableResult
    func copyEditorialMetadata(from source: PhotoCapture? = nil) -> Task<Void, Never>? {
        guard let capture = source ?? focusedCapture, canCopyEditorialMetadata(from: capture),
              let lease = activeTab?.lease else { return nil }
        let draft = draftStore.draft(for: capture.id).flatMap { $0.isDirty ? $0 : nil }
        let patch = draft?.edits.patch
        let order = preferences.metadataReadOrder
        editorialCopyTask?.cancel()
        let request = UUID()
        editorialCopyRequest = request
        editorialCopySource = capture
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                withExtendedLifetime(lease) {}
                if editorialCopyRequest == request {
                    editorialCopyRequest = nil
                    editorialCopyTask = nil
                    editorialCopySource = nil
                }
            }
            do {
                let snapshot = try await metadata.readEditorialMetadataSnapshot(
                    for: capture, applying: patch, expectedSidecarVersion: draft?.snapshot.version, readOrder: order
                )
                guard !Task.isCancelled, editorialCopyRequest == request else { return }
                editorialClipboard = EditorialClipboard(sourceName: capture.filename, snapshot: snapshot)
            } catch {
                if !Task.isCancelled { notice = "Couldn’t copy metadata from \(capture.filename). \(error.localizedDescription)" }
            }
        }
        editorialCopyTask = task
        return task
    }

    func pasteEditorialMetadata(surface: ReviewMode? = nil) {
        let mode = surface ?? activeReviewMode
        guard canPasteEditorialMetadata(in: mode), let clipboard = editorialClipboard, let tab = activeTab else { return }
        let role: ReviewWindow = mode == .grid ? .contactSheet : .preview
        let staged: EditorialMetadataDraft
        if let scope = selectionMetadataScope(in: mode) {
            refreshSelectionMetadata(in: mode)
            guard stageSelectionMetadataPaste(clipboard, in: scope),
                  let session = selectionMetadataSession(for: scope) else { return }
            staged = session.draft
        } else if let capture = tab.focused(in: mode), let draft = inspectorDraft(for: capture) {
            let paste = SingleEditorialPaste(
                tabID: tab.id, capture: capture, expectedSidecarVersion: draft.snapshot.version,
                clipboard: clipboard, fields: clipboard.initialChecks(preferences.metadataPasteFields), origin: mode
            )
            editorialPastes[capture.id] = paste
            staged = paste.draft
        } else { return }
        captionFocusRequest = nil
        if batchEditor.window == role { batchEditor.window = nil }
        let focus = focusCoordinator(for: role)
        focus.pendingPasteApply = metadataSaveAction(in: mode).isEnabled ? staged : nil
        if let window = windowRouter.window(for: role), window === NSApp?.keyWindow {
            focus.returnToPhoto(in: window, stagingPaste: true)
        }
    }

    // Return can follow Paste before SwiftUI mounts the focused Apply button.
    func awaitingPasteFocus(in mode: ReviewMode) -> Bool {
        let role: ReviewWindow = mode == .grid ? .contactSheet : .preview
        guard let draft = focusCoordinator(for: role).pendingPasteApply else { return false }
        if let scope = selectionMetadataScope(in: mode) {
            return selectionMetadataSession(for: scope)?.draft === draft
        }
        guard let capture = activeTab?.focused(in: mode) else { return false }
        return editorialPastes[capture.id]?.draft === draft
    }

    func rememberMetadataPaste(_ draft: EditorialMetadataDraft) {
        guard let clipboard = draft.clipboard else { return }
        clipboard.appliedClears = draft.checked.filter { draft.value(for: $0) == .empty }
        rememberMetadataPasteFields(draft.checked)
    }

    func rememberMetadataPasteFields(_ fields: Set<InspectorField>) {
        guard fields != preferences.metadataPasteFields else { return }
        preferences.metadataPasteFields = fields
        savePreferences()
    }

    func discardEditorialPaste(for capture: PhotoCapture) {
        guard !marksStore.isWriting(capture.id) || editorialPastes[capture.id]?.canFollowMark(in: marksStore) == true else { return }
        editorialPastes.removeValue(forKey: capture.id)
        if marksStore.error(for: capture.id) != nil {
            reloadMetadata(capture)
        }
    }
}
