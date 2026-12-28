import AppKit
import FrameReviewCore

extension ReviewPasteboard {
    /// Finder needs one item per URL. Text consumers need one list per selection.
    static func writePhotos(_ captures: [PhotoCapture], to board: NSPasteboard) -> Bool {
        let files = ReviewPhotoDrag.outboundFiles(for: captures)
        let items = files.map { file in
            let item = NSPasteboardItem()
            item.setString(file.url.absoluteString, forType: .fileURL)
            return item
        }
        guard items.first?.setString(captures.map(\.filename).joined(separator: "\n"), forType: .string) == true
        else { return false }
        board.clearContents()
        return board.writeObjects(items)
    }
}

extension Workspace {
    func loadPhotoTransferHistory() async {
        guard transferReservations == nil else { return }
        if historyTask == nil { refreshHistory() }
        await historyTask?.value
    }

    /// Clipboard Copy and native drags both publish file URLs to a pasteboard.
    func currentPhotosForPasteboard(_ selection: PhotoFileSelection) async throws -> [PhotoCapture] {
        await loadPhotoTransferHistory()
        try await awaitEarlierMetadata(for: selection)
        let verified = selection.captures
        let current = try await Task.detached(priority: .userInitiated) {
            try PhotoLibrary.currentCompanions(of: verified)
        }.value
        guard selection.captures == verified else {
            throw HandoffAdmissionError(reason: "Photos changed. Review them and try again.")
        }
        if let reason = current.lazy.compactMap({ self.executionHandoffBlock(for: $0) }).first {
            throw HandoffAdmissionError(reason: reason)
        }
        return current
    }

    /// Keep the original selection through outstanding saves. A later Copy always wins.
    @discardableResult
    func copyToClipboard(_ photos: [PhotoCapture], board: NSPasteboard = ReviewPasteboard.destination) -> Task<Bool, Never>? {
        guard let tab = activeTab, !isQuitting, !hasReviewModal, !photos.isEmpty,
              photos.allSatisfy({ tab.byID[$0.id] == $0 && !$0.hasAmbiguousCompanions && pendingMutationBlock(for: $0.id) == nil }) else { return nil }
        let request = PhotoFileSelection(photos, lease: tab.lease)
        if tab.isRemote { return saveServerPhotos(request, for: .copy, board: board) }
        acceptFileCommand(request)
        transferWorkflow.pendingClipboard = request
        let changeCount = board.changeCount
        return Task { [self] in
            defer { finishFileCommand(request) }
            do {
                let current = try await currentPhotosForPasteboard(request)
                guard transferWorkflow.pendingClipboard === request, !isQuitting, !Task.isCancelled,
                      board.changeCount == changeCount else { return false }
                guard ReviewPasteboard.writePhotos(current, to: board) else {
                    throw HandoffAdmissionError(reason: "The photos couldn’t be copied to the clipboard.")
                }
                return true
            } catch {
                if transferWorkflow.pendingClipboard === request, !isQuitting { notice = error.localizedDescription }
                return false
            }
        }
    }
}
