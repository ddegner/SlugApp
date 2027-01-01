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
    var tabID: UUID
    var origin: ReviewMode
    var capture: PhotoCapture
    var expectedSidecarVersion: XMPVersion
    let clipboard: EditorialClipboard
    let draft: EditorialMetadataDraft

    func canFollowMark(in store: ReviewMarksStore) -> Bool {
        store.entry(for: capture.id).hasQueuedMark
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
        if let server = serverReview, server.draft.isPaste, server.dirty, server.draftTargets == [id] { return true }
        return editorialPastes[id]?.draft.hasPendingChanges == true || selectionMetadataState.failedPastes[id] != nil
    }

    func dismissEmptyPastesLeavingFocus() {
        serverReview?.dismissEmptyPasteLeavingFocus()
        guard !editorialPastes.isEmpty else { return }
        for (id, paste) in editorialPastes where !paste.draft.hasPendingChanges
            && (editingPhoto?.id != id || activeID != paste.tabID) {
            editorialPastes[id] = nil
        }
    }

    var canCopyEditorialMetadata: Bool {
        guard let capture = focusedCapture else { return false }
        return canCopyEditorialMetadata(from: capture)
    }

    func canCopyEditorialMetadata(from capture: PhotoCapture) -> Bool {
        if let server = serverReview {
            return !isQuitting && !hasReviewModal && activeTab === server.tab && server.editorialSnapshot(for: capture) != nil
        }
        return editorialCopyInput(for: capture) != nil
    }

    private func editorialCopyInput(for capture: PhotoCapture) -> (patch: XMPPatch?, version: XMPVersion?)? {
        guard !isQuitting, !hasReviewModal, let tab = activeTab, !tab.isRemote, tab.canReviewPhotos,
              tab.byID[capture.id] == capture, !capture.hasAmbiguousCompanions,
              !hasUnorderedWrite(for: capture.id), editorialPastes[capture.id] == nil else { return nil }
        // Only checked corrections to this source belong in the snapshot. The remaining
        // values come from this photo, including fields that differ across the group.
        if let session = selectionMetadataSession(editing: capture), !session.draft.checked.isEmpty {
            guard !session.draft.isPaste, session.canSave, !needsHiddenReview(session.draft),
                  let version = session.copyBaseline(for: capture) else { return nil }
            return (session.draft.patch, version)
        }
        guard let draft = draftStore.draft(for: capture.id), draft.isDirty else { return (nil, nil) }
        guard draft.matches(capture), draft.invalidKeywordInput == nil, marksStore.error(for: capture.id) == nil,
              sidecarWriteProblem(for: capture) == nil else { return nil }
        return (draft.edits.patch, draft.snapshot.version)
    }

    var canPasteEditorialMetadata: Bool { canPasteEditorialMetadata(in: activeReviewMode) }

    func canPasteEditorialMetadata(in mode: ReviewMode) -> Bool {
        pasteMetadataAction(in: mode).isEnabled
    }

    func pasteMetadataAction(
        in mode: ReviewMode, clicked: [PhotoCapture]? = nil, choose: ((EditorialClipboard) -> Void)? = nil
    ) -> ReviewCommandAction {
        guard let clipboard = editorialClipboard else { return .init(isEnabled: false, reason: "Copy metadata first.") {} }
        guard let tab = activeTab else { return .unavailable }
        let current = tab.editingTargets(in: mode)
        let targets = clicked ?? current
        let needsFocus = targets != current
        guard !needsFocus || (targets.count == 1 && choose != nil) else { return .unavailable }
        let lease = tab.lease
        // Only a single clicked photo can need a change of focus. A group already
        // belongs to this editor, so keep its scope with the captured photos.
        let scope = targets.count > 1 ? selectionMetadataScope(in: mode) : nil
        func problem() -> String? {
            editorialPasteProblem(for: targets, in: tab, scope: scope, needsFocus: needsFocus)
        }
        let reason = problem()
        return .init(isEnabled: reason == nil, reason: reason) {
            guard self.activeTab === tab, tab.lease === lease, self.editorialClipboard === clipboard,
                  tab.editingTargets(in: mode) == current, problem() == nil else { return }
            if needsFocus { choose?(clipboard) }
            else { self.stageEditorialPaste(clipboard, targets: targets, scope: scope, in: mode, tab: tab) }
        }
    }

    /// A menu that moved focus can only finish in the clicked photo's editor.
    func pasteAfterFocus(_ clipboard: EditorialClipboard, to photo: PhotoCapture, in mode: ReviewMode, tab: ReviewTab) {
        guard editorialClipboard === clipboard, tab.editingTarget(in: mode).photo == photo else { return }
        if let reason = editorialPasteProblem(for: [photo], in: tab, scope: nil, needsFocus: false) {
            notice = reason
            return
        }
        stageEditorialPaste(clipboard, targets: [photo], scope: nil, in: mode, tab: tab)
    }

    private func editorialPasteProblem(
        for targets: [PhotoCapture], in tab: ReviewTab, scope: SelectionMetadataScope?, needsFocus: Bool
    ) -> String? {
        guard !reviewInteractionBlocked else { return "Finish the open dialog first." }
        guard editorialCopyRequest == nil else { return "Wait for Copy Metadata to finish." }
        guard let first = targets.first else { return "Choose a photo to receive metadata." }
        if tab.isRemote {
            guard let server = serverReview, server.tab === tab else { return "Reconnect to the server." }
            return server.pasteProblem(for: targets)
        }
        for photo in targets {
            guard tab.byID[photo.id] == photo else { return XMPStoreError.sourceChanged.localizedDescription }
            if let problem = metadataWriteProblem(for: photo, in: tab) { return "\(photo.filename). \(problem)" }
            if marksStore.isWriting(photo.id) && !marksStore.entry(for: photo.id).hasQueuedMark {
                return "Wait for \(photo.filename) to finish saving."
            }
            if editorialPastes[photo.id] != nil || selectionMetadataState.failedPastes[photo.id] != nil
                || draftStore.draft(for: photo.id)?.isDirty == true {
                return "Finish editing \(photo.filename) first."
            }
        }
        if targets.count > 1 {
            guard let scope else { return "Check the selected photos." }
            if let session = selectionMetadataSession(for: scope), !session.canStagePaste {
                return session.message ?? "Finish editing the selected photos first."
            }
        } else if !needsFocus && inspectorDraft(for: first) == nil {
            return "Wait for the photo’s metadata to load."
        }
        return nil
    }

    @discardableResult
    func copyEditorialMetadata(from source: PhotoCapture? = nil) -> Task<Void, Never>? {
        guard let capture = source ?? focusedCapture else { return nil }
        if let server = serverReview {
            guard !isQuitting, !hasReviewModal, activeTab === server.tab,
                  let snapshot = server.editorialSnapshot(for: capture) else { return nil }
            editorialCopyTask?.cancel()
            editorialCopyTask = nil
            editorialCopyRequest = nil
            editorialClipboard = EditorialClipboard(sourceName: capture.filename, snapshot: snapshot)
            return nil
        }
        guard let input = editorialCopyInput(for: capture), let lease = activeTab?.lease else { return nil }
        let order = preferences.metadataReadOrder
        editorialCopyTask?.cancel()
        let request = UUID()
        editorialCopyRequest = request
        let inputs = PhotoFileSelection([capture], lease: lease)
        acceptFileCommand(inputs, access: .editorialSnapshot)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                finishFileCommand(inputs)
                if editorialCopyRequest == request {
                    editorialCopyRequest = nil
                    editorialCopyTask = nil
                }
            }
            do {
                try await awaitEarlierMetadata(for: inputs)
                let capture = inputs.captures[0]
                let snapshot = try await metadata.readEditorialMetadataSnapshot(
                    for: capture, applying: input.patch, expectedSidecarVersion: input.version, readOrder: order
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
        pasteMetadataAction(in: surface ?? activeReviewMode).perform()
    }

    private func stageEditorialPaste(
        _ clipboard: EditorialClipboard, targets: [PhotoCapture], scope: SelectionMetadataScope?,
        in mode: ReviewMode, tab: ReviewTab
    ) {
        let role = mode.window
        let staged: EditorialMetadataDraft
        if tab.isRemote {
            guard let server = serverReview, server.tab === tab,
                  let editor = server.stagePaste(clipboard, photos: targets, in: mode) else { return }
            staged = editor
        } else if let scope {
            refreshSelectionMetadata(in: mode)
            guard stageSelectionMetadataPaste(clipboard, in: scope),
                  let session = selectionMetadataSession(for: scope) else { return }
            staged = session.draft
        } else if let capture = targets.first, targets.count == 1,
                  let draft = inspectorDraft(for: capture) {
            let paste = SingleEditorialPaste(
                tabID: tab.id, capture: capture, expectedSidecarVersion: draft.snapshot.version,
                clipboard: clipboard, fields: clipboard.initialChecks(preferences.metadataPasteFields), origin: mode
            )
            editorialPastes[capture.id] = paste
            staged = paste.draft
        } else { return }
        windowCommands(for: role)?.revealDetails?()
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
        let role = mode.window
        guard let draft = focusCoordinator(for: role).pendingPasteApply else { return false }
        if let server = serverReview {
            return server.draft === draft && server.matchesDraft(server.tab.editingTargets(in: mode).map(\.id))
        }
        if let scope = selectionMetadataScope(in: mode) {
            return selectionMetadataSession(for: scope)?.draft === draft
        }
        guard let capture = activeTab?.editingTarget(in: mode).photo else { return false }
        return editorialPastes[capture.id]?.draft === draft
    }

    func rememberMetadataPaste(_ clipboard: EditorialClipboard, edits: InspectorEdits) {
        clipboard.appliedClears = Set(edits.compactMap { $0.value == .clear ? $0.key : nil })
        rememberMetadataPasteFields(Set(edits.keys))
    }

    func rememberMetadataPasteFields(_ fields: Set<InspectorField>) {
        guard fields != preferences.metadataPasteFields else { return }
        preferences.metadataPasteFields = fields
        savePreferences()
    }

    func discardEditorialPaste(for capture: PhotoCapture) {
        guard !marksStore.isWriting(capture.id) || editorialPastes[capture.id]?.canFollowMark(in: marksStore) == true else { return }
        editorialPastes.removeValue(forKey: capture.id)
        selectionMetadataState.failedPastes[capture.id] = nil
        if marksStore.error(for: capture.id) != nil {
            reloadMetadata(capture)
        }
    }
}
