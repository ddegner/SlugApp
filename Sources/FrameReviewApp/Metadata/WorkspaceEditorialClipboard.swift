import Foundation
import FrameReviewCore

struct EditorialClipboard {
    let sourceName: String
    let snapshot: EditorialMetadataSnapshot
}

struct SingleEditorialPaste {
    let tabID: UUID
    let capture: PhotoCapture
    let expectedSidecarVersion: XMPVersion
    let clipboard: EditorialClipboard

    func preview(on destination: XMPMetadata) -> XMPMetadata {
        let source = clipboard.snapshot.values
        var values = destination
        values.caption = source.caption
        values.headline = source.headline
        values.keywords = source.keywords
        values.creator = source.creator
        values.credit = source.credit
        values.copyright = source.copyright
        for field in IPTCField.allCases where field.group != .review {
            values.iptc[field] = source.iptc[field]
        }
        return values
    }
}

extension Workspace {
    var canCopyEditorialMetadata: Bool {
        guard let capture = focusedCapture else { return false }
        return canCopyEditorialMetadata(from: capture)
    }

    func canCopyEditorialMetadata(from capture: PhotoCapture) -> Bool {
        guard !isQuitting, !hasReviewModal, let tab = activeTab, tab.canReviewPhotos,
              tab.byID[capture.id] == capture, !capture.hasAmbiguousCompanions,
              !marksStore.entry(for: capture.id).isPending, editorialPastes[capture.id] == nil else { return false }
        guard let draft = draftStore.session(for: capture.id).draft, draft.isDirty else { return true }
        return draft.source == capture.primary && draft.invalidKeywordInput == nil && marksStore.entry(for: capture.id).error == nil
            && sidecarWriteProblem(for: capture) == nil && !draftStore.recoveredIDs.contains(capture.id)
    }

    var canPasteEditorialMetadata: Bool {
        guard editorialClipboard != nil else { return false }
        let scope = selectionMetadataScope
        return canPasteEditorialMetadata(editingSelection: scope != nil,
                                         session: selectionMetadataSession(for: scope))
    }

    func canPasteEditorialMetadata(editingSelection: Bool, session: SelectionMetadataSession?) -> Bool {
        guard !isQuitting, !hasReviewModal, editorialCopyRequest == nil,
              editorialClipboard != nil, let tab = activeTab else { return false }
        if editingSelection {
            guard tab.canWrite else { return false }
            guard let session else { return true }
            return session.isLoading || session.canStagePaste
        }
        guard let capture = focusedCapture, canWriteMetadata(for: capture, in: tab),
              !marksStore.entry(for: capture.id).isPending, editorialPastes[capture.id] == nil,
              let draft = inspectorDraft(for: capture) else { return false }
        return !draft.isDirty
    }

    @discardableResult
    func copyEditorialMetadata(from source: PhotoCapture? = nil) -> Task<Void, Never>? {
        guard let capture = source ?? focusedCapture, canCopyEditorialMetadata(from: capture),
              let lease = activeTab?.lease else { return nil }
        let draft = draftStore.session(for: capture.id).draft.flatMap { $0.isDirty ? $0 : nil }
        let patch = draft.map(changedFields)
        editorialCopyTask?.cancel()
        let request = UUID()
        editorialCopyRequest = request
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                withExtendedLifetime(lease) {}
                if editorialCopyRequest == request {
                    editorialCopyRequest = nil
                    editorialCopyTask = nil
                }
            }
            do {
                let snapshot = try await metadata.readEditorialMetadataSnapshot(
                    for: capture, applying: patch, expectedSidecarVersion: draft?.snapshot.version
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

    func pasteEditorialMetadata() {
        guard canPasteEditorialMetadata, let clipboard = editorialClipboard, let tab = activeTab else { return }
        if let scope = selectionMetadataScope {
            refreshSelectionMetadata()
            if let load = selectionMetadataLoadTask {
                Task { [weak self] in
                    await load.value
                    guard let self, !isQuitting, !hasReviewModal else { return }
                    _ = stageSelectionMetadataPaste(clipboard.snapshot, sourceName: clipboard.sourceName, in: scope)
                }
            } else {
                _ = stageSelectionMetadataPaste(clipboard.snapshot, sourceName: clipboard.sourceName, in: scope)
            }
        } else if let capture = focusedCapture, let draft = inspectorDraft(for: capture) {
            editorialPastes[capture.id] = SingleEditorialPaste(
                tabID: tab.id, capture: capture, expectedSidecarVersion: draft.snapshot.version, clipboard: clipboard
            )
        }
    }

    func discardEditorialPaste(for capture: PhotoCapture) {
        guard !marksStore.entry(for: capture.id).isPending else { return }
        editorialPastes.removeValue(forKey: capture.id)
        if marksStore.entry(for: capture.id).error != nil {
            reloadMetadata(capture)
        }
    }
}
