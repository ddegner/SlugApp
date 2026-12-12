import AppKit

extension Workspace {
    func registerTransferWindow(_ window: NSWindow, for draft: TransferDraft) {
        guard dialog === draft, draft.windowPresentationID != nil, draft.purpose.window != nil else { return }
        transferWorkflow.window = window
    }

    func transferWindow(for draft: TransferDraft) -> NSWindow? {
        dialog === draft && draft.windowPresentationID != nil ? transferWorkflow.window : nil
    }

    func fitIngestWindow(for draft: TransferDraft, overflow: CGFloat) {
        guard draft.purpose == .ingest, !draft.committing, overflow > 2,
              let window = transferWindow(for: draft), !window.inLiveResize,
              let usable = window.screen?.visibleFrame else { return }
        var frame = window.frame
        let newHeight = min(frame.height + overflow.rounded(.up), usable.height)
        guard newHeight > frame.height else { return }
        frame.origin.y = max(usable.minY, min(frame.maxY, usable.maxY) - newHeight)
        frame.size.height = newHeight
        window.setFrame(frame, display: true)
    }

    func hasTransferPicker(for draft: TransferDraft) -> Bool {
        folderPicker?.draftID == draft.id
    }

    func canEditTransferDraft(_ draft: TransferDraft) -> Bool {
        dialog === draft && draft.windowPresentationID != nil && !isQuitting
            && !draft.preparing && !draft.committing && !hasTransferPicker(for: draft)
            && !draft.hasReview
    }

    func cancelTransferDraft(_ draft: TransferDraft, closeNativeWindow: Bool = true) {
        guard !draft.committing else { return }
        finishTransferDraft(draft, closeNativeWindow: closeNativeWindow)
    }

    func finishTransferDraft(_ draft: TransferDraft, closeNativeWindow: Bool = true) {
        guard dialog === draft, !hasTransferPicker(for: draft) else { return }
        let window = closeNativeWindow ? transferWindow(for: draft) : nil
        transferWorkflow.draft = nil
        window?.close()
    }
}
