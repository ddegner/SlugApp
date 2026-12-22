import CryptoKit
import Darwin
import Foundation

extension FileOperations {
    /// An error can arrive after rename(2) succeeded. Only an exact recorded
    /// destination and a vacant source prove that this job made the change.
    func observedRenameOutcome(_ item: FileJobItem) -> OperationOutcome {
        do {
            let folder = try validatedDirectory(for: item)
            let from = item.source.lastPathComponent
            let to = item.destination.lastPathComponent
            let source = try folder.version(from, distinctFrom: to)
            let destination = try folder.version(to, distinctFrom: from)
            if source == item.sourceVersion, destination == nil {
                return item.status == .pending ? .unattempted : .failed
            }
            if source == nil, let published = item.publishedRenameVersion, destination == published {
                return .verified
            }
        } catch { return .uncertain }
        return .uncertain
    }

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

    private struct Capture: Hashable {
        let role: FileJobRole
        let index: Int
    }

    /// A matching name alone cannot settle another card's split capture.
    func resolveIngestInspections(with finished: FileJob) throws {
        guard finished.isIngest else { return }
        var verified: [URL: FileJobItem] = [:]
        for item in finished.items where item.verifiedCopyVersion != nil { verified[item.destination] = item }
        guard !verified.isEmpty else { return }
        for var job in try journal.unfinished(kind: .copy) where job.id != finished.id && job.isIngest {
            var changed = false
            let groups = Dictionary(grouping: job.items.indices) {
                Capture(role: job.items[$0].role, index: job.items[$0].group)
            }
            for indexes in groups.values {
                guard let first = indexes.first, job.items[first].needsIngestInspection == true,
                      let capture = verified[job.items[first].destination] else { continue }
                guard indexes.allSatisfy({ index in
                    let old = job.items[index]
                    guard let new = verified[old.destination] else { return false }
                    return new.group == capture.group && new.role == old.role
                        && new.source == old.source && new.sourceVersion == old.sourceVersion
                        && new.folderIdentity == old.folderIdentity && new.volumeUUID == old.volumeUUID
                        && (old.verifiedSHA256 == nil || old.verifiedSHA256 == new.verifiedSHA256)
                }) else { continue }
                for index in indexes { job.items[index].needsIngestInspection = false }
                changed = true
            }
            guard changed else { continue }
            if job.items.allSatisfy({ $0.needsIngestInspection != true && $0.stageCleanupIssue == nil }) {
                job.items[0].batchPublication = .retained
            }
            try journal.updateBatch(job.items, jobID: job.id)
        }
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
        guard !job.items.isEmpty else { return }
        if job.isIngest && job.ingestEnding == nil {
            job.items[0].ingestEnding = ending
            job.items[0].ingestReportPending = true
            try journal.update(job.items[0], jobID: job.id)
        }
        guard !job.isComplete else { return }
        if job.kind == .rename {
            guard job.isManagedBatch else { return }
            // A running worker already recorded the failed operation. After a crash,
            // only the first unfinished rename could have reached the filesystem.
            if let index = job.items.firstIndex(where: { $0.status != .complete }) {
                let item = job.items[index]
                if item.observedRename == nil && (ending == .interrupted || item.publishedRenameVersion != nil) {
                    job.items[index].observedRename = observedRenameOutcome(item)
                }
            }
            job.items[0].batchPublication = .retained
        } else {
            var unresolved = false
            var directories: [URL: JobDirectory] = [:]
            for index in job.items.indices where job.items[index].status != .complete {
                let item = job.items[index]
                // The worker journals the private file before it can publish anything.
                // A missing volume says nothing about the items we never started.
                guard item.stageIdentity != nil else { continue }
                do {
                    let folder = try validatedCopyDirectory(for: item, using: &directories)
                    if item.reviewedReplacement == nil, item.unpublishedStageCleaned != true {
                        try removePrivateStage(item, in: folder)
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
                    if item.unpublishedStageCleaned != true {
                        job.items[index].stageCleanupIssue = "Check the temporary copy. \(error.localizedDescription)"
                    }
                    unresolved = true
                }
            }
            if job.isIngest {
                // A complete primary and an untouched backup are independent.
                // A RAW without its requested sidecar is a split capture.
                let groups = Dictionary(grouping: job.items.indices) {
                    Capture(role: job.items[$0].role, index: job.items[$0].group)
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

    private func removePrivateStage(_ item: FileJobItem, in folder: JobDirectory) throws {
        guard let identity = item.stageIdentity else { return }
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
