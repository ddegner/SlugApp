import CryptoKit
import Foundation

extension FileOperations {
    func reconcileCopy(
        _ index: Int, in job: inout FileJob, folder: JobDirectory, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter
    ) throws -> Bool {
        let item = job.items[index]
        let outputName = item.destination.lastPathComponent
        if let reviewed = item.reviewedCopyOutput {
            try verifyReviewedCopy(index, reviewed: reviewed, in: job, folder: folder, captures: &captures)
            job.items[index].verifiedSHA256 = reviewed.digest
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }
        let existing = try folder.state(outputName)
        let replacement = try item.reviewedReplacement.map { expected in
            guard let existing else { throw FileOperationError.changed(item.destination) }
            return try FileVersion(state: existing, url: item.destination) == expected
        } ?? false
        if existing != nil, !replacement {
            guard item.stageVerified != false, let digest = item.verifiedSHA256, let identity = item.stageIdentity else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            let output = try ReadFile(folder: folder, name: outputName)
            guard output.version.identity == identity, try output.consume() == digest else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            try folder.sync()
            try captures.check(index, in: folder, job: job)
            guard try folder.version(outputName) == output.version else {
                throw FileOperationError.duplicateDestination(item.destination)
            }
            try trashReplacedCopy(index, in: &job, folder: folder)
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }

        if item.stageVerified != false, let digest = item.verifiedSHA256,
           let identity = item.stageIdentity, try folder.contains(item.stageName) {
            let staged = try ReadFile(folder: folder, name: item.stageName)
            guard staged.version.identity == identity, try staged.consume() == digest else {
                throw FileOperationError.unverified(item.destination)
            }
            try publishCopy(index, in: &job, folder: folder, verifiedVersion: staged.version, captures: &captures)
            try markComplete(index, in: &job, reporter: &reporter)
            return true
        }
        return false
    }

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

    func finishReviewedCopies(
        _ verified: inout [VerifiedCopyCompletion], in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        guard !verified.isEmpty else { return }
        try Task.checkCancellation()
        try finishCopyCompletions(&verified, in: &job, reporter: &reporter)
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
            reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: true)
        }
        verified.removeAll(keepingCapacity: true)
    }
}
