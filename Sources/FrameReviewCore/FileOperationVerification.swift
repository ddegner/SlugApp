import CryptoKit
import Foundation

extension FileOperations {
    func verifyReviewedCopy(
        _ index: Int, reviewed: ReviewedCopyOutput, in job: FileJob, folder: JobDirectory,
        captures: inout DestinationCaptureIndex
    ) throws {
        let item = job.items[index]
        try item.checkPhotoCopySourceVersion()
        try captures.check(index, in: folder, job: job)
        guard try folder.version(item.destination.lastPathComponent) == reviewed.version else {
            throw FileOperationError.changed(item.destination)
        }
        try folder.checkPathIdentity()
    }

    func finishCopyCompletions(
        _ verified: inout [VerifiedCopyCompletion], in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        guard !verified.isEmpty else { return }
        let completed = verified.map { index, digest in
            var item = job.items[index]
            item.status = .complete
            item.error = nil
            item.failure = nil
            item.verifiedSHA256 = digest
            return item
        }
        try journal.updateBatch(completed, jobID: job.id)
        for (verification, item) in zip(verified, completed) {
            let index = verification.index
            let previousStatus = job.items[index].status
            job.items[index] = item
            reporter.record(job, at: index, previousStatus: previousStatus)
        }
        verified.removeAll(keepingCapacity: true)
    }
}
