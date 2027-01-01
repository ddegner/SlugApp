import Foundation
import FrameReviewCore

struct ReviewFolderDrop {
    let action: FileTransferAction
    let transfers: [ReviewFolderTransfer]
    let sources: [FolderLease]
    let destination: FolderLease
    let sourceParents: [FolderLease]
}

extension Workspace {
    func previewFolderDrop(_ urls: [URL], into destination: URL, action: FileTransferAction = .move) -> ReviewFolderDrop? {
        guard canAcceptFolderTransfer, !urls.isEmpty else { return nil }
        let sources = urls.compactMap(FolderLease.droppedFolder)
        guard sources.count == urls.count else { return nil }
        do {
            let parent = try? access.authorization(for: destination)
            let output = tabs.first { $0.lease.url == destination }?.lease ?? FolderLease(destination, parent: parent)
            let parents = action == .move ? sources.compactMap { try? access.authorization(for: $0.url.deletingLastPathComponent()) } : []
            let transfers = try sources.map { try FileOperations.previewReviewFolderTransfer($0.url, into: output.url, action: action) }
            let caseSensitive = PhotoLibrary.caseSensitiveNames(at: output.url)
            let names = transfers.map { PhotoLibrary.identifierComponent($0.destination.lastPathComponent, caseSensitive: caseSensitive) }
            guard Set(names).count == transfers.count else { return nil }
            if action == .move {
                // Moving a parent and its child in one drag would invalidate the child's reviewed path.
                for move in transfers {
                    guard !transfers.contains(where: {
                        $0.source != move.source && move.source.pathComponents.starts(with: $0.source.pathComponents)
                    }) else { return nil }
                }
            }
            return ReviewFolderDrop(action: action, transfers: transfers, sources: sources, destination: output, sourceParents: parents)
        } catch { return nil }
    }

    /// Pending and failed writes can outlive the tab that submitted them.
    enum FolderMetadataCheck { case accepting, afterSaves, current }

    func folderMetadataBlock(for roots: [URL], at stage: FolderMetadataCheck = .current) -> String? {
        func overlaps(_ id: String) -> Bool {
            roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
        }
        if stage == .accepting, marksStore.pendingIDs.contains(where: { overlaps($0) && hasUnorderedWrite(for: $0) }) {
            return "Wait for the metadata save in this folder to finish."
        }
        if stage != .afterSaves {
            if drafts.contains(where: { id, draft in
                guard draft.isDirty, overlaps(id) else { return false }
                return stage == .current || hasUnsubmittedDraft(for: id)
            }) {
                return "Save the metadata drafts in this folder first."
            }
            if pendingMetadataEdit(stage == .accepting ? .drafts : .all, matching: overlaps) != nil ||
                (stage == .current && reservedMetadataPhotoIDs.contains(where: overlaps)) {
                return "Resolve unfinished metadata edits in this folder first."
            }
        }
        if stage != .accepting && (metadataSaves.interruptedSidecars.keys.contains(where: overlaps)
            || marksStore.unresolvedFiles.keys.contains(where: overlaps)) {
            return "Resolve unfinished metadata edits in this folder first."
        }
        return nil
    }

    func folderCaptures(within folders: [URL]) -> [PhotoCapture] {
        var directories: [URL: Bool] = [:]
        var seen = Set<String>()
        return tabs.flatMap(\.captures).filter { capture in
            guard seen.insert(capture.id).inserted else { return false }
            if let included = directories[capture.directory] { return included }
            let included = folders.contains { PhotoLibrary.fileURL(capture.directory, isWithin: $0, allowsEqual: true) }
            directories[capture.directory] = included
            return included
        }
    }

    func folderMutationBlock(for folders: [URL], copying: Bool = false) -> String? {
        guard !folders.isEmpty else { return nil }
        guard let transferReservations else { return "Wait for transfer history to finish loading." }
        func includesReservation(_ id: String) -> Bool {
            folders.contains { PhotoLibrary.captureID(id, isWithin: $0, caseSensitive: false) }
        }
        if let reservation = transferReservations.values.first(where: { $0.captureIDs.contains(where: includesReservation) }) {
            return reservation.message
        }
        if copying { return folderMetadataBlock(for: folders, at: .afterSaves) }
        if let captureOneReceiptReadError { return captureOneReceiptReadError }
        if let block = folderMetadataBlock(for: folders) { return block }
        if pendingTrashCaptureIDs.contains(where: { id in folders.contains { PhotoLibrary.captureID(id, isWithin: $0) } }) {
            return "Finish moving photos to Trash first."
        }
        for original in captureOneCatalogReceipts.values.flatMap(\.originals) {
            if folders.contains(where: { PhotoLibrary.fileURL(original, isWithin: $0) }) {
                return "Use Capture One to move folders containing referenced originals."
            }
        }
        return folderCaptures(within: folders).lazy.compactMap { self.renameDraftBlock(for: $0) }.first
    }
}
