import CryptoKit
import Darwin
import Foundation
import FrameReviewMetadata

extension FileOperations {
    func runCopies(
        _ indexes: [Int], in job: inout FileJob, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter, stopOnFailure: Bool, publishedCompletions: inout [VerifiedCopyCompletion],
        nextInput: FileJobItem?
    ) throws {
        var writers: [Int: CopyWriter] = [:]
        defer {
            if stopOnFailure {
                for index in indexes {
                    guard let writer = writers[index] else { continue }
                    do {
                        try writer.removeUnpublishedStage()
                        job.items[index].unpublishedStageCleaned = true
                    } catch {
                        job.items[index].stageCleanupIssue = "Couldn’t remove the temporary copy. \(error.localizedDescription)"
                    }
                    do {
                        try journal.update(job.items[index], jobID: job.id)
                    } catch {
                        let message = "Couldn’t save the temporary-copy cleanup in the transfer journal. \(error.localizedDescription)"
                        let cleanup = job.items[index].stageCleanupIssue
                        job.items[index].stageCleanupIssue = [cleanup, message].compactMap { $0 }.joined(separator: " ")
                    }
                    if job.items[index].stageCleanupIssue != nil {
                        reporter.reportCleanupIssue(job, at: index)
                    }
                }
            }
        }
        for index in indexes where job.items[index].status != .complete {
            try Task.checkCancellation()
            do {
                let folder = try validatedDirectory(for: job.items[index])
                if try reconcileCopy(index, in: &job, folder: folder, captures: &captures, reporter: &reporter) { continue }
                try job.items[index].checkExpectedSidecarAbsence()

                if job.items[index].stageIdentity == nil, try folder.contains(job.items[index].stageName) {
                    // A previous process may have stopped before recording the file it created.
                    // Leave the unowned path untouched and reserve a different staging name.
                    job.items[index].stageToken = UUID()
                    try journal.update(job.items[index], jobID: job.id)
                }
                let item = job.items[index]
                let writer = try CopyWriter(folder: folder, item: item)
                writers[index] = writer
                job.items[index].stageIdentity = writer.identity
                job.items[index].stageVerified = false
                job.items[index].unpublishedStageCleaned = nil
                job.items[index].stageCleanupIssue = nil
                job.items[index].status = .pending
                job.items[index].error = nil
                job.items[index].failure = nil
                try journal.update(job.items[index], jobID: job.id)
                if item.status == .failed {
                    reporter.record(job, at: index, previousStatus: item.status, reportLegacy: false)
                }
            } catch {
                try recordFailure(error, stage: .openDestination, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                if stopOnFailure { return }
            }
        }
        guard let firstIndex = indexes.first, !writers.isEmpty else { return }

        let sourceItem = job.items[firstIndex]
        let digest: String
        let revalidatesProjectedImage: Bool
        let metadataIssue: CopyMetadataIssue?
        let streamedSonyEdit: SonyARWXMPLayout.Edit?
        do {
            let sibling: FileJobItem? = stopOnFailure ? nil : indexes.first(where: {
                job.items[$0].status == .complete && job.items[$0].verifiedSHA256 != nil
            }).map { job.items[$0] }
            var rendered: RenderedCopyMetadata
            var canReadOriginal: Bool
            let sonySource: ReadFile?
            if job.isIngest, sourceItem.streamsSonyProjection,
               !indexes.contains(where: { job.items[$0].verifiedSHA256 != nil }) {
                let input = try ReadFile(url: sourceItem.source)
                guard input.version == sourceItem.sourceVersion else { throw FileOperationError.changed(sourceItem.source) }
                sonySource = input
            } else {
                sonySource = nil
            }
            do {
                rendered = try sourceItem.renderTransformedCopy(streamingFrom: sonySource)
                canReadOriginal = sourceItem.copyMetadata == nil
            } catch {
                if error is CancellationError || sibling == nil { throw error }
                rendered = RenderedCopyMetadata()
                canReadOriginal = false
            }
            var generatedDigest = rendered.bytes.map {
                sourceItem.copyMetadata?.plannedDigest ?? PreparedCopyMetadata.digest($0)
            }
            if sourceItem.copyImageMetadata != nil, let sibling, generatedDigest != sibling.verifiedSHA256 {
                // Once a destination verifies, any later backup must use its exact bytes and record the same skip.
                rendered = RenderedCopyMetadata(issue: sibling.metadataIssue)
                generatedDigest = nil
                canReadOriginal = sibling.metadataIssue?.isSkipped == true
            }
            streamedSonyEdit = rendered.sonyEdit
            if let bytes = rendered.bytes, let generatedDigest {
                revalidatesProjectedImage = sourceItem.copyImageMetadata != nil
                metadataIssue = rendered.issue
                for index in indexes {
                    try Task.checkCancellation()
                    guard let writer = writers[index] else { continue }
                    do {
                        try bytes.withUnsafeBytes { try writer.write($0) }
                    } catch {
                        if stopOnFailure { throw CopyWriteFailure(index: index, error: error) }
                        writers[index] = nil
                        try recordFailure(error, stage: .writeCopy, at: index, in: &job, reporter: &reporter)
                    }
                }
                digest = generatedDigest
            } else {
                let source: ReadFile
                let requiredDigest: String?
                if stopOnFailure || sonySource != nil, canReadOriginal {
                    source = try sonySource ?? ReadFile(url: sourceItem.source)
                    guard source.version == sourceItem.sourceVersion else { throw FileOperationError.changed(sourceItem.source) }
                    requiredDigest = sonySource == nil ? indexes.compactMap { job.items[$0].verifiedSHA256 }.first
                        : sourceItem.copyImageMetadata?.strictProjection?.digest
                    revalidatesProjectedImage = sourceItem.copyImageMetadata != nil
                    metadataIssue = rendered.issue
                } else if canReadOriginal, let original = try? ReadFile(url: sourceItem.source),
                   original.version == sourceItem.sourceVersion {
                    source = original
                    requiredDigest = indexes.compactMap { job.items[$0].verifiedSHA256 }.first
                    revalidatesProjectedImage = sourceItem.copyImageMetadata != nil && sibling == nil
                    metadataIssue = rendered.issue
                } else if let existing = sibling {
                    source = try ReadFile(url: existing.destination)
                    requiredDigest = existing.verifiedSHA256
                    revalidatesProjectedImage = false
                    metadataIssue = existing.metadataIssue
                } else {
                    throw FileOperationError.changed(sourceItem.source)
                }
                var failures: [Int: FileOperationError] = [:]
                let orderedWriters = indexes.compactMap { index in writers[index].map { (index, $0) } }
                digest = try source.consume(writers: orderedWriters, failures: &failures, stopOnFailure: stopOnFailure,
                                            overlapHashing: job.isIngest, sonyEdit: streamedSonyEdit)
                if let plannedDigest = sourceItem.copyMetadata?.plannedDigest, digest != plannedDigest {
                    throw FileOperationError.originalSourceRequired(sourceItem.source)
                }
                if let requiredDigest, digest != requiredDigest {
                    if source.url != sourceItem.source { throw FileOperationError.originalSourceRequired(sourceItem.source) }
                    throw FileOperationError.changed(source.url)
                }
                if source.url == sourceItem.source, try FileVersion.read(source.url) != sourceItem.sourceVersion {
                    throw FileOperationError.changed(source.url)
                }
                for (index, failure) in failures {
                    writers[index] = nil
                    try recordFailure(failure, stage: .writeCopy, at: index, in: &job, reporter: &reporter)
                }
                // Keep the source volume reading while the destination stages are synchronized and checked.
                if let nextInput, nextInput.status == .pending, nextInput.stageIdentity == nil, nextInput.reviewedCopyOutput == nil,
                   !nextInput.transformsCopy || nextInput.streamsSonyProjection, !Task.isCancelled, !writers.isEmpty,
                   writers.values.allSatisfy({ $0.folder.device != source.device }),
                   let next = try? ReadFile(url: nextInput.source), next.version == nextInput.sourceVersion,
                   next.device == source.device {
                    next.adviseReadAhead()
                }
            }
        } catch let failure as CopyWriteFailure {
            try recordFailure(failure.error, stage: .writeCopy, at: failure.index, in: &job, reporter: &reporter)
            return
        } catch {
            if error is CancellationError { throw error }
            for index in indexes where writers[index] != nil {
                try recordFailure(error, stage: .readSource, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                if stopOnFailure { return }
            }
            reporter.report(job)
            return
        }

        for index in indexes {
            guard let writer = writers[index] else { continue }
            try Task.checkCancellation()
            var stage = FileOperationFailure.Stage.writeCopy
            do {
                let synchronized = try writer.sync(modified: sourceItem.sourceVersion.modified)
                stage = .verifyCopy
                try fault(job.items[index], .afterStageSync)
                let staged = try ReadFile(folder: writer.folder, name: job.items[index].stageName)
                guard staged.version == synchronized,
                      sourceItem.copyMetadata?.plannedByteCount == nil || synchronized.byteCount == sourceItem.plannedCopyBytes,
                      try staged.consume(overlapHashing: job.isIngest) == digest else {
                    throw FileOperationError.unverified(job.items[index].destination)
                }
                if let streamedSonyEdit {
                    try streamedSonyEdit.verify(in: staged.metadataFile)
                    try XMPStore.checkSonyARWProjectionAllowed(at: sourceItem.source)
                }
                job.items[index].stageIdentity = synchronized.identity
                job.items[index].verifiedSHA256 = digest
                job.items[index].metadataIssue = metadataIssue
                if sourceItem.transformsCopy { job.items[index].verifiedOutputByteCount = synchronized.byteCount }
                job.items[index].stageVerified = true
                if let metadataIssue { throw FileOperationError.unavailable(sourceItem.source, metadataIssue.reason) }
                if job.isManagedBatch {
                    job.items[index].batchStageVersion = staged.version
                    try journal.update(job.items[index], jobID: job.id)
                    writers[index] = nil
                    continue
                }
                try journal.update(job.items[index], jobID: job.id)
                stage = .publishCopy
                try publishCopy(index, in: &job, folder: writer.folder, verifiedVersion: staged.version,
                                captures: &captures, revalidateProjectedImage: revalidatesProjectedImage)
                if reporter.hasVerifiedPrimaryCapture {
                    // The verified-stage receipt already supports recovery from a published file.
                    publishedCompletions.append((index, digest))
                } else {
                    try markComplete(index, in: &job, reporter: &reporter)
                }
                writers[index] = nil
            } catch {
                try recordFailure(error, stage: stage, at: index, in: &job, reporter: &reporter)
                if stopOnFailure { return }
            }
        }
    }

    func publishCopy(
        _ index: Int, in job: inout FileJob, folder: JobDirectory, verifiedVersion: FileVersion,
        captures: inout DestinationCaptureIndex, revalidateProjectedImage: Bool = false
    ) throws {
        let item = job.items[index]
        try fault(item, .beforePublish)
        if item.reviewedMembers != nil { try item.verifyPublicationSource() }
        guard try folder.version(item.stageName) == verifiedVersion else {
            throw FileOperationError.unverified(item.destination)
        }
        let outputName = item.destination.lastPathComponent
        try captures.check(index, in: folder, job: job)
        if revalidateProjectedImage {
            do {
                try item.checkPhotoCopySourceVersion()
            } catch {
                // This stage failed source verification and must not be reused by recovery.
                job.items[index].stageVerified = false
                job.items[index].verifiedSHA256 = nil
                throw error
            }
        }
        try item.checkExpectedSidecarAbsence()
        if let replaced = item.reviewedReplacement {
            try item.checkPhotoCopySourceVersion()
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.destination, in: folder)
            try folder.exchange(item.stageName, verifiedVersion, with: outputName, replaced)
        } else {
            try folder.move(item.stageName, to: outputName, expectedSource: verifiedVersion.identity)
        }
        try folder.sync()
        try fault(item, .afterPublish)
        try captures.check(index, in: folder, job: job)
        guard let published = try folder.version(outputName), published.matchesAfterRename(verifiedVersion) else {
            throw FileOperationError.unverified(item.destination)
        }
        if job.isIngest || job.isHistoryReplay { job.items[index].publishedCopyVersion = published }
        try trashReplacedCopy(index, in: &job, folder: folder)
    }

    func trashReplacedCopy(_ index: Int, in job: inout FileJob, folder: JobDirectory) throws {
        let item = job.items[index]
        guard let replaced = item.reviewedReplacement else { return }
        let archiveName = ".frame-review-replaced-\(item.id.uuidString)"
        let leaf = item.destination.lastPathComponent
        let stage = try folder.version(item.stageName)
        let priorArchive = try folder.openSubfolderIfPresent(archiveName)
        guard stage != nil || priorArchive != nil else { return }
        var previousFile = folder.url.appendingPathComponent(item.stageName)
        do {
            let archive = try priorArchive ?? folder.createSubfolder(archiveName)
            if let stage {
                guard stage.matchesAfterRename(replaced) else { throw FileOperationError.changed(previousFile) }
                try folder.move(item.stageName, to: leaf, expectedSource: replaced.identity, in: archive)
                previousFile = archive.url.appendingPathComponent(leaf)
                try folder.sync()
                try archive.sync()
            } else {
                previousFile = archive.url.appendingPathComponent(leaf)
            }
            if let archived = try archive.version(leaf) {
                guard archived.matchesAfterRename(replaced) else { throw FileOperationError.changed(previousFile) }
                job.items[index].displacedDestination = try FileLocationReceipt(
                    original: previousFile, folder: archive, version: archived
                ).moveToTrash().restoringTo(item.destination, in: folder)
                try journal.update(job.items[index], jobID: job.id)
            }
            folder.removeEmptySubfolder(archiveName, identity: archive.identity)
        } catch {
            throw FileOperationError.unavailable(item.destination, "The earlier version may be at \(previousFile.path). \(error.localizedDescription)")
        }
    }

    func runRenames(
        _ indexes: [Int], in job: inout FileJob, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter, captureOneCatalogs: inout [URL: Bool]
    ) throws {
        // Validate every remaining companion before moving any member of its group.
        let pending = indexes.filter { job.items[$0].status != .complete }
        var work: [(Int, JobDirectory)] = []
        var checkedSourceStems: Set<String> = []
        var checkedStems: Set<String> = []
        do {
            try checkCaptureOneProtectionAvailable()
            for index in pending {
                let item = job.items[index]
                let folder = try validatedDirectory(for: item)
                try folder.checkCaptureOneSettings()
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                let stem = PhotoLibrary.captureID(for: item.destination, caseSensitive: folder.caseSensitive)
                let old = try folder.version(from, distinctFrom: to)
                let new = from == to ? old : try folder.version(to, distinctFrom: from)
                if from != to, checkedSourceStems.insert(
                    PhotoLibrary.captureID(for: item.source, caseSensitive: folder.caseSensitive)
                ).inserted {
                    try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                }
                if old == nil, let new, new.matchesAfterRename(item.sourceVersion) {
                    guard item.matchesPublishedRename(new) else { throw FileOperationError.changed(item.destination) }
                    try folder.sync()
                    try captures.check(index, in: folder, job: job)
                    guard try folder.version(to, distinctFrom: from) == new else { throw FileOperationError.changed(item.destination) }
                    checkedStems.insert(stem)
                    try markComplete(index, in: &job, reporter: &reporter, reportLegacy: false)
                    continue
                }
                if checkedStems.insert(stem).inserted {
                    try captures.check(index, in: folder, job: job)
                }
                guard old == item.sourceVersion else { throw FileOperationError.changed(item.source) }
                if from == to {
                    guard try folder.version(from) == old else { throw FileOperationError.changed(item.source) }
                    try markComplete(index, in: &job, reporter: &reporter, reportLegacy: false)
                    continue
                }
                guard new == nil else { throw FileOperationError.duplicateDestination(item.destination) }
                try checkCaptureOneSource(item.source, in: folder)
                let hasCatalog: Bool
                if let checked = captureOneCatalogs[folder.url] {
                    hasCatalog = checked
                } else {
                    hasCatalog = try folder.containsCaptureOneCatalog()
                    captureOneCatalogs[folder.url] = hasCatalog
                }
                if hasCatalog { throw FileOperationError.dirtyCaptureOneFolder(folder.url) }
                work.append((index, folder))
            }
        } catch {
            for index in pending where job.items[index].status != .complete {
                try recordFailure(error, stage: .plan, at: index, in: &job, reporter: &reporter, reportLegacy: false)
            }
            return
        }

        for (index, folder) in work {
            try Task.checkCancellation()
            let item = job.items[index]
            do {
                try fault(item, .beforePublish)
                let from = item.source.lastPathComponent
                let to = item.destination.lastPathComponent
                guard try folder.version(from, distinctFrom: to) == item.sourceVersion else {
                    throw FileOperationError.changed(item.source)
                }
                try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                try captures.check(index, in: folder, job: job)
                try folder.move(from, to: to, expectedSource: item.sourceVersion.identity)
                try folder.sync()
                if item.reviewHistoryReplay == true || job.isManagedBatch {
                    guard let published = try folder.version(to, distinctFrom: from), published.matchesAfterRename(item.sourceVersion) else {
                        throw FileOperationError.unverified(item.destination)
                    }
                    // Pin the exact revision before another member can move or the failure is reported.
                    job.items[index].publishedRenameVersion = published
                    try journal.update(job.items[index], jobID: job.id)
                }
                try fault(item, .afterPublish)
                try checkRenameSource(item, indexes: indexes, in: job, folder: folder)
                try captures.check(index, in: folder, job: job)
                guard let published = try folder.version(to, distinctFrom: from), job.items[index].matchesPublishedRename(published) else {
                    throw FileOperationError.unverified(item.destination)
                }
                try markComplete(index, in: &job, reporter: &reporter)
            } catch {
                try recordFailure(error, stage: .rename, at: index, in: &job, reporter: &reporter, reportLegacy: false)
                // Retain previously published members. Only explicit Undo may reverse them.
                break
            }
        }
    }

    func checkRenameSource(_ item: FileJobItem, indexes: [Int], in job: FileJob, folder: JobDirectory) throws {
        let leaf = item.source.lastPathComponent
        guard let stem = folder.captureStem(leaf) else { return }

        func checkCandidate(_ candidate: String) throws {
            guard let state = try folder.regularState(candidate) else { return }
            let url = folder.url.appendingPathComponent(candidate)
            guard let planned = indexes.lazy.map({ job.items[$0] }).first(where: {
                $0.source.deletingLastPathComponent().path == folder.url.path &&
                    folder.matches(candidate, $0.source.lastPathComponent)
            }) else {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: url)
            }
            let from = planned.source.lastPathComponent
            let to = planned.destination.lastPathComponent
            if from != to, folder.matches(from, to), try folder.version(from, distinctFrom: to) == nil,
               let moved = try folder.version(to, distinctFrom: from), planned.matchesPublishedRename(moved) { return }
            if try FileVersion(state: state, url: url) == planned.sourceVersion { return }
            if planned.source != planned.destination,
               let published = try folder.regularState(planned.destination.lastPathComponent),
               try FileVersion(state: published, url: planned.destination).matchesAfterRename(planned.sourceVersion) {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: url)
            }
            throw FileOperationError.changed(planned.source)
        }

        try checkCandidate(leaf)
        try folder.forEachOtherCompanion(of: leaf, stem: stem, checkCandidate)
    }

    func validatedDirectory(for item: FileJobItem) throws -> JobDirectory {
        let url = item.destination.deletingLastPathComponent()
        let folder = try JobDirectory(url: url, writable: true)
        guard folder.identity == item.folderIdentity, folder.volumeUUID == item.volumeUUID else {
            throw FileOperationError.changed(url)
        }
        return folder
    }

    func validatedCopyDirectory(for item: FileJobItem, using directories: inout [URL: JobDirectory]) throws -> JobDirectory {
        let url = item.destination.deletingLastPathComponent()
        if let folder = directories[url] {
            guard folder.identity == item.folderIdentity, folder.volumeUUID == item.volumeUUID else {
                throw FileOperationError.changed(url)
            }
            do {
                try folder.checkPathIdentity()
                try folder.checkWritableMount()
                return folder
            } catch {
                directories[url] = nil
            }
        }

        let folder = try validatedDirectory(for: item)
        if directories.count == 8 { directories.removeAll(keepingCapacity: true) }
        directories[url] = folder
        return folder
    }

    func markComplete(
        _ index: Int, in job: inout FileJob, reporter: inout ProgressReporter, reportLegacy: Bool = true
    ) throws {
        let previousStatus = job.items[index].status
        job.items[index].status = .complete
        job.items[index].error = nil
        job.items[index].failure = nil
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: reportLegacy)
    }

    func recordFailure(
        _ error: any Error, stage: FileOperationFailure.Stage, at index: Int, in job: inout FileJob, reporter: inout ProgressReporter,
        reportLegacy: Bool = true
    ) throws {
        if error is CancellationError { throw error }
        if let operationError = error as? FileOperationError, case .journal = operationError { throw error }
        let previousStatus = job.items[index].status
        job.items[index].status = .failed
        job.items[index].error = error.localizedDescription
        job.items[index].failure = FileOperationFailure(stage: stage, error: error)
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus, reportLegacy: reportLegacy)
    }
}

struct ProgressReporter {
    enum Callback {
        case job(@Sendable (FileJob) -> Void)
        case destinations(@Sendable (FileJob, CopyDestinations) -> Void)
        case updates(@Sendable (TransferProgressUpdate) -> Void)
    }

    private static let itemLimit = 256
    let callback: Callback
    private var destinationIndex: CopyDestinationIndex?
    private var lastReport: ContinuousClock.Instant?
    private var reportedDestinations: CopyDestinations = .empty
    var completedCount = 0
    var failedCount = 0
    var releasedCaptureIDs: Set<String>?
    var updatedItems: [Int: FileJobItem] = [:]

    var hasVerifiedPrimaryCapture: Bool { destinationIndex?.verifiedPrimaryDirectory != nil }

    func completesNewPrimaryDirectory(_ itemIndices: [Int]) -> Bool {
        destinationIndex?.completesNewPrimaryDirectory(itemIndices) == true
    }

    init(job: FileJob, callback: Callback) {
        self.callback = callback
        if job.kind == .copy {
            let tracksReservations: Bool
            if case .job = callback { tracksReservations = false }
            else { tracksReservations = true }
            destinationIndex = CopyDestinationIndex(job: job, tracksReservations: tracksReservations)
        }
        if case .updates = callback {
            releasedCaptureIDs = []
            for item in job.items {
                if item.status == .complete { completedCount += 1 }
                if item.status == .failed { failedCount += 1 }
            }
        }
    }

    mutating func report(_ job: FileJob, force: Bool = false) {
        let now = ContinuousClock().now
        let initial = lastReport == nil
        guard force || (lastReport?.duration(to: now) ?? .zero) >= .milliseconds(150) else { return }
        switch callback {
        case let .job(receive):
            receive(job)
        case let .destinations(receive):
            reportedDestinations = destinationIndex?.destinations ?? .empty
            receive(job, reportedDestinations)
        case let .updates(receive):
            guard force || !updatedItems.isEmpty else { return }
            receive(TransferProgressUpdate(
                jobID: job.id,
                primary: destinationIndex?.primary ?? .empty,
                backup: destinationIndex?.backup ?? .empty,
                completedCount: completedCount,
                failedCount: failedCount,
                totalCount: job.items.count,
                verifiedPrimaryDirectory: destinationIndex?.verifiedPrimaryDirectory,
                newlyVerifiedPrimaryDirectories: destinationIndex?.takeNewlyVerifiedPrimaryDirectories() ?? [],
                initialWaitingCaptureIDs: initial ? destinationIndex?.waitingCaptureIDs : nil,
                releasedCaptureIDs: releasedCaptureIDs ?? [],
                updatedItems: Array(updatedItems.values)
            ))
            updatedItems.removeAll(keepingCapacity: true)
            releasedCaptureIDs = []
        }
        lastReport = now
    }

    mutating func record(_ job: FileJob, at index: Int, previousStatus: FileJobStatus, reportLegacy: Bool) {
        let item = job.items[index]
        let justCompleted = item.status == .complete && previousStatus != .complete
        let primaryBecameReady = justCompleted && destinationIndex?.complete(index, releases: &releasedCaptureIDs) == true

        if case .updates = callback {
            guard item.status != previousStatus || item.status == .failed else { return }
            if justCompleted { completedCount += 1 }
            if item.status != previousStatus {
                if item.status == .failed { failedCount += 1 }
                if previousStatus == .failed { failedCount -= 1 }
            }
            updatedItems[index] = item
            report(job, force: primaryBecameReady || updatedItems.count >= Self.itemLimit)
        } else if reportLegacy {
            report(job, force: primaryBecameReady)
        }
    }

    mutating func reportCleanupIssue(_ job: FileJob, at index: Int) {
        updatedItems[index] = job.items[index]
        report(job, force: true)
    }

    mutating func finish(_ job: FileJob) -> CopyDestinations {
        report(job, force: true)
        if case .updates = callback { return destinationIndex?.destinations ?? .empty }
        return reportedDestinations
    }
}
