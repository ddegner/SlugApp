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
                guard folderMoveBlock(transfers) == nil else { return nil }
            }
            return ReviewFolderDrop(action: action, transfers: transfers, sources: sources, destination: output, sourceParents: parents)
        } catch { return nil }
    }

    /// Acquire after draining earlier writes. A new edit cannot slip in during copying.
    func reserveFolderSnapshot(_ roots: [URL]) throws {
        func overlaps(_ id: String) -> Bool {
            roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
        }
        guard !metadataSaves.writes.keys.contains(where: overlaps),
              !metadataPending.contains(where: overlaps),
              !drafts.contains(where: { overlaps($0.key) && $0.value.isDirty }),
              !editorialPastes.keys.contains(where: overlaps),
              !metadataSaves.interruptedSidecars.keys.contains(where: overlaps),
              !metadataSaves.embeddingIssues.keys.contains(where: overlaps),
              !folderCaptures(within: roots).contains(where: { metadataSaves.hasAdmission(for: $0.id) }) else {
            throw HandoffAdmissionError(reason: "Resolve unfinished metadata edits before copying this folder.")
        }
        transferWorkflow.snapshotRoots = roots
    }

    func folderCaptures(within folders: [URL]) -> [PhotoCapture] {
        var directories: [URL: Bool] = [:]
        return tabs.flatMap(\.captures).filter { capture in
            if let included = directories[capture.directory] { return included }
            let included = folders.contains { PhotoLibrary.fileURL(capture.directory, isWithin: $0, allowsEqual: true) }
            directories[capture.directory] = included
            return included
        }
    }

    func folderMoveBlock(_ moves: [ReviewFolderTransfer]) -> String? {
        folderMutationBlock(for: moves.map(\.source))
    }

    func folderMutationBlock(for folders: [URL]) -> String? {
        guard !folders.isEmpty else { return nil }
        if let captureOneReceiptReadError { return captureOneReceiptReadError }
        guard let transferReservations else { return "Wait for transfer history to finish loading." }
        func includesReservation(_ id: String) -> Bool {
            folders.contains { PhotoLibrary.captureID(id, isWithin: $0, caseSensitive: false) }
        }
        func includesCapture(_ id: String) -> Bool {
            folders.contains { PhotoLibrary.captureID(id, isWithin: $0) }
        }
        if let reservation = transferReservations.values.first(where: { $0.captureIDs.contains(where: includesReservation) }) {
            return reservation.message
        }
        if drafts.contains(where: { includesCapture($0.key) && $0.value.isDirty }) {
            return "Save the metadata drafts in this folder before moving it."
        }
        let reservedTrash = trashingPhotoIDs.union(pendingTrashCaptureIDs)
        if metadataPending.contains(where: includesCapture)
            || editorialPastes.keys.contains(where: includesCapture)
            || reservedTrash.contains(where: includesCapture) {
            return "Finish saving metadata in this folder before moving it."
        }
        for original in captureOneCatalogReceipts.values.flatMap(\.originals) {
            if folders.contains(where: { PhotoLibrary.fileURL(original, isWithin: $0) }) {
                return "Use Capture One to move folders containing referenced originals."
            }
        }
        return folderCaptures(within: folders).lazy.compactMap { self.renameDraftBlock(for: $0) }.first
    }
}
