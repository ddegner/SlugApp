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
        for var job in try journal.unfinished(kind: nil, includePendingReports: true) {
            // A confirmed but unstarted plan still belongs to its caller.
            guard job.isManagedBatch || (job.kind == .copy && job.items.first?.started == true) else { continue }
            if job.items.first?.batchPublication != .retained {
                try sealInterruptedBatch(&job, ending: job.failedCount > 0 ? .failed : .interrupted)
            }
            if !job.isIngest || job.items.first?.ingestReportPending == true { recovered.append(job) }
        }
        return recovered
    }

    /// Clear only the reporting obligation. Inspection of an unresolved output
    /// still protects the affected capture after the warning is acknowledged.
    public func finishIngestReport(_ id: UUID, ending: IngestEnding) throws {
        guard var first = try journal.load(id)?.items.first, first.ingestReportPending == true else { return }
        first.ingestReportPending = nil
        first.ingestEnding = ending
        try journal.update(first, jobID: id)
    }

    func sealInterruptedBatch(_ job: inout FileJob, ending: IngestEnding) throws {
        guard !job.isComplete, !job.items.isEmpty else { return }
        if job.isIngest && job.ingestEnding == nil {
            job.items[0].ingestEnding = ending
            job.items[0].ingestReportPending = true
            try journal.update(job.items[0], jobID: job.id)
        }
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
            if job.isIngest {
                // A complete primary and an untouched backup are independent.
                // A RAW without its requested sidecar is a split capture.
                struct Group: Hashable { let role: FileJobRole; let index: Int }
                let groups = Dictionary(grouping: job.items.indices) {
                    Group(role: job.items[$0].role, index: job.items[$0].group)
                }
                for indexes in groups.values {
                    let complete = indexes.filter { job.items[$0].status == .complete }
                    var inspect = !complete.isEmpty && complete.count != indexes.count
                    for index in indexes {
                        let item = job.items[index]
                        if item.status != .complete {
                            inspect = inspect || item.outcome == .uncertain
                            continue
                        }
                        do {
                            let folder = try validatedCopyDirectory(for: item, using: &directories)
                            try folder.checkPathIdentity()
                            let leaf = item.destination.lastPathComponent
                            if let expected = item.publishedCopyVersion ?? item.reviewedCopyOutput?.version {
                                if try folder.version(leaf) != expected { inspect = true }
                            } else {
                                // Older receipts have the published identity and checksum only.
                                let file = try ReadFile(folder: folder, name: leaf)
                                guard file.version.identity == item.stageIdentity,
                                      try file.consume(cancellable: false) == item.verifiedSHA256,
                                      try folder.version(leaf) == file.version else { inspect = true; continue }
                            }
                        } catch { inspect = true }
                    }
                    for index in indexes { job.items[index].needsIngestInspection = inspect }
                    unresolved = unresolved || inspect
                }
            }
            if !unresolved && (job.isIngest || job.isManagedBatch || job.completedCount == 0) {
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
