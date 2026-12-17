import CryptoKit
import Darwin
import Foundation

extension FileOperations {
    /// Never restart an interrupted batch. On a later mount reverse only journal-owned changes.
    public func recoverPhotoBatches() throws -> [FileJob] {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        var recovered: [FileJob] = []
        for var job in try journal.unfinished(kind: nil, batchesOnly: true) {
            if job.items[0].batchPublication == .applying {
                job.items[0].error = "The operation was interrupted."
            }
            try reverseBatch(&job)
            recovered.append(job)
        }
        return recovered
    }

    func reverseBatch(_ job: inout FileJob) throws {
        guard job.isManagedBatch, !job.wasReversed else { return }
        job.items[0].batchPublication = .reversing
        try journal.update(job.items[0], jobID: job.id)
        var blocked = false
        for index in job.items.indices.reversed() {
            let item = job.items[index]
            job.items[index].status = .failed
            do {
                if job.kind == .rename { try reverseRename(item) }
                else { try reverseCopy(item) }
                job.items[index].unpublishedStageCleaned = true
                job.items[index].stageCleanupIssue = nil
            } catch {
                blocked = true
                job.items[index].stageCleanupIssue = "Could not undo \(item.destination.lastPathComponent). \(error.localizedDescription)"
            }
        }
        if !blocked {
            job.items[0].batchPublication = .reversed
            let first = job.items[0]
            if first.createdCopyFolder == true {
                let url = first.destination.deletingLastPathComponent()
                let root = try? JobDirectory(url: url.deletingLastPathComponent(), writable: true)
                root?.removeEmptySubfolder(url.lastPathComponent, identity: first.folderIdentity)
            }
        }
        try journal.updateBatch(job.items, jobID: job.id)
    }

    private func reverseRename(_ item: FileJobItem) throws {
        let from = item.source.lastPathComponent
        let to = item.destination.lastPathComponent
        guard from != to else { return }
        let folder = try validatedDirectory(for: item)
        if let original = try folder.version(from, distinctFrom: to), original.matchesAfterRename(item.sourceVersion) { return }
        guard let published = try folder.version(to, distinctFrom: from),
              published.matchesAfterRename(item.sourceVersion),
              item.publishedRenameVersion == nil || item.publishedRenameVersion == published else {
            throw FileOperationError.changed(item.destination)
        }
        try folder.move(to, to: from, expectedSource: published.identity)
        try folder.sync()
        guard try folder.version(from, distinctFrom: to)?.matchesAfterRename(item.sourceVersion) == true else {
            throw FileOperationError.unverified(item.source)
        }
    }

    private func reverseCopy(_ item: FileJobItem) throws {
        guard item.reviewedCopyOutput == nil, item.reviewedReplacement == nil, let identity = item.stageIdentity else { return }
        let folder = try validatedDirectory(for: item)
        let output = item.destination.lastPathComponent
        if let version = try folder.version(output), version.identity == identity {
            guard item.matchesPublishedCopy(version), let digest = item.verifiedSHA256,
                  try ReadFile(folder: folder, name: output).consume(cancellable: false) == digest,
                  try folder.version(output) == version else { throw FileOperationError.changed(item.destination) }
            // Quarantine under our unique stage name before removing anything. Never unlink a user's output path.
            try folder.move(output, to: item.stageName, expectedSource: identity)
        }
        if let state = try folder.state(item.stageName) {
            guard state.st_nlink == 1, FileIdentity(state) == identity else { throw FileOperationError.changed(item.destination) }
            if let digest = item.verifiedSHA256, item.stageVerified == true {
                let file = try ReadFile(folder: folder, name: item.stageName)
                guard try file.consume(cancellable: false) == digest, try folder.version(item.stageName) == file.version else {
                    throw FileOperationError.changed(item.destination)
                }
            }
            guard unlinkat(folder.descriptor, item.stageName, 0) == 0 else { throw ioError(item.destination) }
            try folder.sync()
        }
    }
}
