import AppKit
import FrameReviewCore

extension ReviewPasteboard {
    /// Finder needs one item per URL. Text consumers need one list per selection.
    static func writePhotos(_ captures: [PhotoCapture], to board: NSPasteboard) -> Bool {
        guard !captures.isEmpty, !captures.contains(where: \.hasAmbiguousCompanions) else { return false }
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
    /// Keep the original selection through outstanding saves. A later Copy always wins.
    @discardableResult
    func copyToClipboard(_ photos: [PhotoCapture], board: NSPasteboard = ReviewPasteboard.destination) -> Task<Bool, Never>? {
        guard let tab = activeTab, !isQuitting, !hasReviewModal, !photos.isEmpty,
              photos.allSatisfy({ tab.byID[$0.id] == $0 && !$0.hasAmbiguousCompanions }) else { return nil }
        let request = PhotoDropSelection(photos, lease: tab.lease)
        transferWorkflow.pendingClipboard = request
        let changeCount = board.changeCount
        return Task { [self] in
            do {
                if transferReservations == nil {
                    if historyTask == nil { refreshHistory() }
                    await historyTask?.value
                }
                try await awaitMetadataForDelivery(photos)
                let verified = request.captures
                if let reason = verified.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
                    throw HandoffAdmissionError(reason: reason)
                }
                let changed = try await Task.detached(priority: .userInitiated) {
                    try PhotoLibrary.firstChangedReviewedCapture(verified)
                        ?? verified.first { $0.files.contains { !$0.isCurrent() } }
                }.value
                guard transferWorkflow.pendingClipboard === request, !isQuitting, !Task.isCancelled,
                      board.changeCount == changeCount else { return false }
                guard changed == nil, request.captures == verified, tab.lease === request.lease,
                      verified.allSatisfy({ deliveryHandoffBlock(for: $0) == nil }) else {
                    throw HandoffAdmissionError(reason: "Photos changed. Review them and copy again.")
                }
                guard ReviewPasteboard.writePhotos(verified, to: board) else {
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
