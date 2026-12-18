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
        for var job in try journal.unfinished(kind: nil, batchesOnly: true) {
            try sealInterruptedBatch(&job)
            recovered.append(job)
        }
        return recovered
    }

    func sealInterruptedBatch(_ job: inout FileJob) throws {
        guard job.isManagedBatch, !job.isComplete else { return }
        if job.kind == .copy {
            for index in job.items.indices where job.items[index].status != .complete {
                let item = job.items[index]
                guard item.batchStageVersion != nil, item.reviewedReplacement == nil else { continue }
                do {
                    try removePrivateStage(item)
                    job.items[index].unpublishedStageCleaned = true
                } catch {
                    job.items[index].stageCleanupIssue = "Check the temporary copy. \(error.localizedDescription)"
                }
            }
        }
        job.items[0].batchPublication = .retained
        try journal.updateBatch(job.items, jobID: job.id)
    }

    private func removePrivateStage(_ item: FileJobItem) throws {
        guard let identity = item.stageIdentity else { return }
        let folder = try validatedDirectory(for: item)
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
