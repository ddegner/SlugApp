import Foundation
import FrameReviewCore

struct ReviewFolderDrop {
    let moves: [ReviewFolderMove]
    let sources: [FolderLease]
    let destination: FolderLease
    let sourceParents: [FolderLease]
}

extension Workspace {
    func previewFolderDrop(_ urls: [URL], into destination: URL) -> ReviewFolderDrop? {
        guard canAcceptFolderMove, !urls.isEmpty else { return nil }
        let sources = urls.compactMap(FolderLease.droppedFolder)
        guard sources.count == urls.count else { return nil }
        do {
            let parent = try? access.authorization(for: destination)
            let output = tabs.first { $0.lease.url == destination }?.lease ?? FolderLease(destination, parent: parent)
            let parents = sources.compactMap { try? access.authorization(for: $0.url.deletingLastPathComponent()) }
            let moves = try sources.map { try FileOperations.previewReviewFolderMove($0.url, into: output.url) }
            guard Set(moves.map(\.destination)).count == moves.count else { return nil }
            // Moving a parent and its child in one drag would invalidate the child's reviewed path.
            for move in moves {
                guard !moves.contains(where: {
                    $0.source != move.source && move.source.pathComponents.starts(with: $0.source.pathComponents)
                }) else { return nil }
            }
            guard folderMoveBlock(moves) == nil else { return nil }
            return ReviewFolderDrop(moves: moves, sources: sources, destination: output, sourceParents: parents)
        } catch { return nil }
    }

    func folderMoveCaptures(_ moves: [ReviewFolderMove]) -> [PhotoCapture] {
        var directories: [URL: Bool] = [:]
        return tabs.flatMap(\.captures).filter { capture in
            if let included = directories[capture.directory] { return included }
            let path = capture.directory.resolvingSymlinksInPath().pathComponents
            let included = moves.contains { path.starts(with: $0.source.pathComponents) }
            directories[capture.directory] = included
            return included
        }
    }

    func folderMoveBlock(_ moves: [ReviewFolderMove]) -> String? {
        if let captureOneReceiptReadError { return captureOneReceiptReadError }
        guard let transferReservations else { return "Wait for transfer history to finish loading." }
        func folded(_ value: String) -> String {
            value.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        let prefixes = moves.map { folded($0.source.path + "/") }
        func includes(_ id: String) -> Bool {
            let key = folded(id)
            return prefixes.contains { key.hasPrefix($0) }
        }
        if let reservation = transferReservations.values.first(where: { $0.captureIDs.contains(where: includes) }) {
            return reservation.message
        }
        if drafts.contains(where: { includes($0.key) && $0.value.isDirty }) {
            return "Save the metadata drafts in this folder before moving it."
        }
        if metadataPending.contains(where: includes) || editorialPastes.keys.contains(where: includes) {
            return "Finish saving metadata in this folder before moving it."
        }
        for original in captureOneCatalogReceipts.values.flatMap(\.originals) {
            let path = original.resolvingSymlinksInPath().pathComponents
            if moves.contains(where: { path.starts(with: $0.source.pathComponents) }) {
                return "Use Capture One to move folders containing referenced originals."
            }
        }
        return folderMoveCaptures(moves).lazy.compactMap { self.renameDraftBlock(for: $0) }.first
    }
}
