import CryptoKit
import Darwin
import Foundation

extension FileOperations {
    /// An interrupted publication is terminal. Never move or unlink published files
    /// during inspection. Only clean a private staging file with matching proof.
    public func recoverPhotoBatches() throws -> [FileJob] {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        var recovered: [FileJob] = []
        for var job in try journal.unfinished(kind: nil) {
            // A confirmed but unstarted plan still belongs to its caller.
            guard job.isManagedBatch || (job.kind == .copy && job.items.first?.started == true) else { continue }
            try sealInterruptedBatch(&job)
            recovered.append(job)
        }
        return recovered
    }

    func sealInterruptedBatch(_ job: inout FileJob) throws {
        guard !job.isComplete, !job.items.isEmpty else { return }
        if job.kind == .rename {
            guard job.isManagedBatch else { return }
            job.items[0].batchPublication = .retained
        } else {
            var unresolved = false
            var directories: [URL: JobDirectory] = [:]
            for index in job.items.indices where job.items[index].status != .complete {
                let item = job.items[index]
                do {
                    let folder = try validatedCopyDirectory(for: item, using: &directories)
                    try folder.checkPathIdentity()
                    if item.stageIdentity != nil, item.reviewedReplacement == nil, item.unpublishedStageCleaned != true {
                        try removePrivateStage(item)
                        job.items[index].unpublishedStageCleaned = true
                    }
                    // After a lost acknowledgment, an existing output cannot be counted as a
                    // failure, a success, or an invitation to repeat the operation.
                    let output = try folder.version(item.destination.lastPathComponent)
                    let staged = try folder.contains(item.stageName)
                    let unknown = staged || item.reviewedCopyOutput != nil || output != item.reviewedReplacement
                    job.items[index].publicationUncertain = unknown
                    unresolved = unresolved || unknown || item.stageCleanupIssue != nil
                } catch {
                    job.items[index].publicationUncertain = true
                    if item.stageIdentity != nil, item.unpublishedStageCleaned != true {
                        job.items[index].stageCleanupIssue = "Check the temporary copy. \(error.localizedDescription)"
                    }
                    unresolved = true
                }
            }
            // A partial companion group still requires inspection. A proven empty
            // destination can be released without losing the failure in the Log.
            if !unresolved && (job.isManagedBatch || job.completedCount == 0) {
                job.items[0].batchPublication = .retained
            }
        }
        try journal.updateBatch(job.items, jobID: job.id)
    }

    private func removePrivateStage(_ item: FileJobItem) throws {
        guard let identity = item.stageIdentity else { return }
        let folder = try validatedDirectory(for: item)
        if let state = try folder.state(item.stageName) {
            guard state.st_nlink == 1, FileIdentity(state) == identity else { throw FileOperationError.changed(item.destination) }
            guard let digest = item.verifiedSHA256, item.stageVerified == true else {
                throw FileOperationError.unverified(item.destination)
            }
            let file = try ReadFile(folder: folder, name: item.stageName)
            guard try file.consume(cancellable: false) == digest, try folder.version(item.stageName) == file.version else {
                throw FileOperationError.changed(item.destination)
            }
            guard unlinkat(folder.descriptor, item.stageName, 0) == 0 else { throw ioError(item.destination) }
            try folder.sync()
        }
    }
}
