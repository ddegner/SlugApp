import Darwin
import Foundation
import FrameReviewMetadata

extension FileOperations {
    func runCopies(
        _ indexes: [Int], in job: inout FileJob, captures: inout DestinationCaptureIndex,
        reporter: inout ProgressReporter, publishedCompletions: inout [VerifiedCopyCompletion],
        nextInput: FileJobItem?
    ) throws {
        var writers: [Int: CopyWriter] = [:]
        defer {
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
        for index in indexes {
            try Task.checkCancellation()
            do {
                let item = job.items[index]
                let folder = try validatedDirectory(for: item)
                if let reviewed = item.reviewedCopyOutput {
                    try verifyReviewedCopy(index, reviewed: reviewed, in: job, folder: folder, captures: &captures)
                    job.items[index].verifiedSHA256 = reviewed.digest
                    try markComplete(index, in: &job, reporter: &reporter)
                    continue
                }
                let leaf = item.destination.lastPathComponent
                if let replaced = item.reviewedReplacement {
                    guard try folder.version(leaf) == replaced else { throw FileOperationError.changed(item.destination) }
                } else if try folder.contains(leaf) {
                    throw FileOperationError.duplicateDestination(item.destination)
                }
                try item.checkExpectedSidecarAbsence()
                if try folder.contains(item.stageName) {
                    // Leave any unowned path untouched. Every job creates its own private file.
                    job.items[index].stageToken = UUID()
                    try journal.update(job.items[index], jobID: job.id)
                }
                let writer = try CopyWriter(folder: folder, item: job.items[index])
                writers[index] = writer
                job.items[index].stageIdentity = writer.identity
                job.items[index].stageVerified = false
                try journal.update(job.items[index], jobID: job.id)
            } catch {
                try recordFailure(error, stage: .openDestination, at: index, in: &job, reporter: &reporter)
                return
            }
        }
        guard let firstIndex = indexes.first(where: { writers[$0] != nil }) else { return }

        let sourceItem = job.items[firstIndex]
        var attributeSource: ReadFile?
        let digest: String
        let metadataIssue: CopyMetadataIssue?
        let streamedSonyEdit: SonyARWXMPLayout.Edit?
        do {
            let sonySource = job.isIngest && sourceItem.streamsSonyProjection ? try ReadFile(url: sourceItem.source) : nil
            if let sonySource, sonySource.version != sourceItem.sourceVersion { throw FileOperationError.changed(sourceItem.source) }
            let rendered = try sourceItem.renderTransformedCopy(streamingFrom: sonySource)
            streamedSonyEdit = rendered.sonyEdit
            metadataIssue = rendered.issue
            let orderedWriters = indexes.compactMap { index in writers[index].map { (index, $0) } }
            if let bytes = rendered.bytes {
                // Render already verified strict projections and prepared JPEGs against the reviewed digest.
                digest = sourceItem.copyMetadata?.plannedDigest ?? sourceItem.copyImageMetadata?.savedJPEG?.outputDigest
                    ?? sourceItem.copyImageMetadata?.strictProjection?.digest ?? PreparedCopyMetadata.digest(bytes)
                for (index, writer) in orderedWriters {
                    try Task.checkCancellation()
                    do { try bytes.withUnsafeBytes { try writer.write($0) } }
                    catch { throw CopyWriteFailure(index: index, error: error) }
                }
            } else {
                let source = try sonySource ?? ReadFile(url: sourceItem.source)
                guard source.version == sourceItem.sourceVersion else { throw FileOperationError.changed(sourceItem.source) }
                digest = try source.consume(writers: orderedWriters, overlapHashing: job.isIngest, sonyEdit: streamedSonyEdit)
                if let planned = sourceItem.copyImageMetadata?.strictProjection?.digest, digest != planned {
                    throw FileOperationError.changed(source.url)
                }
                if sourceItem.explicitFile == true { attributeSource = source }
                guard try FileVersion.read(source.url) == sourceItem.sourceVersion else {
                    throw FileOperationError.changed(source.url)
                }
                // Keep the source volume reading while the destination stages are synchronized and checked.
                if let nextInput, nextInput.reviewedCopyOutput == nil,
                   !nextInput.transformsCopy || nextInput.streamsSonyProjection, !Task.isCancelled,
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
            try recordFailure(error, stage: .readSource, at: firstIndex, in: &job, reporter: &reporter)
            return
        }

        for index in indexes {
            guard let writer = writers[index] else { continue }
            try Task.checkCancellation()
            var stage = FileOperationFailure.Stage.writeCopy
            do {
                let synchronized: FileVersion
                if let attributeSource {
                    synchronized = try syncDroppedFile(from: attributeSource, to: writer)
                } else {
                    synchronized = try writer.sync(modified: sourceItem.sourceVersion.modified)
                }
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
                try publishCopy(index, in: &job, folder: writer.folder, verifiedVersion: staged.version, captures: &captures)
                if reporter.hasVerifiedPrimaryCapture {
                    // The verified-stage receipt already supports recovery from a published file.
                    publishedCompletions.append((index, digest))
                } else {
                    try markComplete(index, in: &job, reporter: &reporter)
                }
                writers[index] = nil
            } catch {
                try recordFailure(error, stage: stage, at: index, in: &job, reporter: &reporter)
                return
            }
        }
    }

    /// The data fork already went through the verified copy path. Carry Finder tags,
    /// resource forks, permissions and creation time onto that same private stage.
    private func syncDroppedFile(from source: ReadFile, to writer: CopyWriter) throws -> FileVersion {
        var original = stat()
        guard fstat(source.descriptor, &original) == 0 else { throw ioError(source.url) }
        guard fcopyfile(source.descriptor, writer.descriptor, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw ioError(writer.url)
        }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = original.st_birthtimespec
        guard fsetattrlist(writer.descriptor, &attributes, &created, MemoryLayout<timespec>.size, 0) == 0,
              fsync(writer.descriptor) == 0 else {
            throw ioError(writer.url)
        }
        var copy = stat()
        guard fstat(writer.descriptor, &copy) == 0, copy.st_ino == writer.identity.inode,
              copy.st_mode == original.st_mode, copy.st_flags == original.st_flags,
              FileTimestamp(copy.st_mtimespec) == source.version.modified,
              FileTimestamp(copy.st_birthtimespec) == FileTimestamp(created) else {
            throw FileOperationError.unverified(writer.url)
        }
        return try FileVersion(state: copy, url: writer.url)
    }

    func publishCopy(
        _ index: Int, in job: inout FileJob, folder: JobDirectory, verifiedVersion: FileVersion,
        captures: inout DestinationCaptureIndex
    ) throws {
        let item = job.items[index]
        try fault(item, .beforePublish)
        guard try folder.version(item.stageName) == verifiedVersion else {
            throw FileOperationError.unverified(item.destination)
        }
        let outputName = item.destination.lastPathComponent
        try captures.check(index, in: folder, job: job)
        // Copy the confirmed files. A move checks the whole group before retiring originals.
        if job.isPhotoCopy || item.copyImageMetadata != nil || item.reviewedReplacement != nil {
            try item.checkPhotoCopySourceVersion()
        } else {
            try item.checkExpectedSidecarAbsence()
        }
        if let replaced = item.reviewedReplacement {
            try folder.checkCaptureOne()
            try checkCaptureOneSource(item.destination, in: folder)
            try Task.checkCancellation()
            try folder.exchange(item.stageName, verifiedVersion, with: outputName, replaced)
        } else {
            try Task.checkCancellation()
            try folder.move(item.stageName, to: outputName, expectedSource: verifiedVersion.identity)
        }
        try folder.sync()
        try fault(item, .afterPublish)
        // Pin the final revision for Undo. The private stage already passed its checksum.
        guard let published = try folder.version(outputName), published.matchesAfterRename(verifiedVersion) else {
            throw FileOperationError.unverified(item.destination)
        }
        job.items[index].publishedCopyVersion = published
        try trashReplacedCopy(index, in: &job, folder: folder)
    }

    func trashReplacedCopy(_ index: Int, in job: inout FileJob, folder: JobDirectory) throws {
        let item = job.items[index]
        guard let replaced = item.reviewedReplacement else { return }
        let archiveName = ".frame-review-replaced-\(item.id.uuidString)"
        let leaf = item.destination.lastPathComponent
        var previousFile = folder.url.appendingPathComponent(item.stageName)
        do {
            guard try folder.version(item.stageName)?.matchesAfterRename(replaced) == true else {
                throw FileOperationError.changed(previousFile)
            }
            let archive = try folder.createSubfolder(archiveName)
            try folder.move(item.stageName, to: leaf, expectedSource: replaced.identity, in: archive)
            previousFile = archive.url.appendingPathComponent(leaf)
            try folder.sync()
            try archive.sync()
            guard let archived = try archive.version(leaf), archived.matchesAfterRename(replaced) else {
                throw FileOperationError.changed(previousFile)
            }
            job.items[index].displacedDestination = try FileLocationReceipt(
                original: previousFile, folder: archive, version: archived
            ).moveToTrash().restoringTo(item.destination, in: folder, replacing: replaced)
            try journal.update(job.items[index], jobID: job.id)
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
        var work: [(Int, JobDirectory)] = []
        var checkedSourceStems: Set<String> = []
        var checkedStems: Set<String> = []
        for index in indexes {
            do {
                try Task.checkCancellation()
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
                    try checkPhotoSource(item, indexes: indexes, in: job, folder: folder)
                }
                if checkedStems.insert(stem).inserted {
                    try captures.check(index, in: folder, job: job)
                }
                guard old == item.sourceVersion else { throw FileOperationError.changed(item.source) }
                if from == to {
                    try markComplete(index, in: &job, reporter: &reporter)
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
            } catch {
                try recordFailure(error, stage: .plan, at: index, in: &job, reporter: &reporter)
                return
            }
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
                try checkPhotoSource(item, indexes: indexes, in: job, folder: folder)
                try captures.check(index, in: folder, job: job)
                try Task.checkCancellation()
                try folder.move(from, to: to, expectedSource: item.sourceVersion.identity)
                try folder.sync()
                guard let published = try folder.version(to, distinctFrom: from), published.matchesAfterRename(item.sourceVersion) else {
                    throw FileOperationError.unverified(item.destination)
                }
                job.items[index].publishedRenameVersion = published
                if job.isHistoryReplay || job.isManagedBatch {
                    // Pin the revision before a failure can be reported or the next member can move.
                    try journal.update(job.items[index], jobID: job.id)
                }
                try fault(item, .afterPublish)
                try markComplete(index, in: &job, reporter: &reporter)
            } catch {
                try recordFailure(error, stage: .rename, at: index, in: &job, reporter: &reporter)
                // Retain previously published members. Only explicit Undo may reverse them.
                break
            }
        }
    }

    func checkPhotoSource(_ item: FileJobItem, indexes: [Int], in job: FileJob, folder: JobDirectory) throws {
        let leaf = item.source.lastPathComponent
        guard let stem = folder.captureStem(leaf) else { return }

        let members = indexes.map { job.items[$0] }.filter {
            $0.source.deletingLastPathComponent().path == folder.url.path &&
                folder.captureStem($0.source.lastPathComponent) == stem
        }
        let names = members.map { $0.source.lastPathComponent }
        let conflict = try folder.conflictingCompanion(of: leaf, stem: stem, planned: names, removing: true) { candidate, state in
            let url = folder.url.appendingPathComponent(candidate)
            guard let planned = members.first(where: { folder.matches(candidate, $0.source.lastPathComponent) }) else {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: url)
            }
            let from = planned.source.lastPathComponent
            let to = planned.destination.lastPathComponent
            if from != to, folder.matches(from, to), try folder.version(from, distinctFrom: to) == nil,
               let moved = try folder.version(to, distinctFrom: from), planned.matchesPublishedRename(moved) { return }
            if try FileVersion(state: state, url: url) == planned.sourceVersion { return }
            if planned.publishedRenameVersion != nil {
                throw FileOperationError.unplannedSourceCompanion(source: item.source, existing: planned.source)
            }
            throw FileOperationError.changed(planned.source)
        }
        if let conflict {
            throw FileOperationError.unplannedSourceCompanion(
                source: item.source, existing: folder.url.appendingPathComponent(conflict)
            )
        }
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
        _ index: Int, in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        let previousStatus = job.items[index].status
        job.items[index].status = .complete
        job.items[index].observedRename = nil
        job.items[index].error = nil
        job.items[index].failure = nil
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus)
    }

    func recordFailure(
        _ error: any Error, stage: FileOperationFailure.Stage, at index: Int, in job: inout FileJob, reporter: inout ProgressReporter
    ) throws {
        if error is CancellationError { throw error }
        if let operationError = error as? FileOperationError, case .journal = operationError { throw error }
        let previousStatus = job.items[index].status
        job.items[index].status = .failed
        job.items[index].error = error.localizedDescription
        job.items[index].failure = FileOperationFailure(stage: stage, error: error)
        if stage == .rename { job.items[index].observedRename = observedRenameOutcome(job.items[index]) }
        try journal.update(job.items[index], jobID: job.id)
        reporter.record(job, at: index, previousStatus: previousStatus)
    }
}

/// A run starts with pending items only. Both the UI and headless callers
/// receive the same deltas after the corresponding journal write succeeds.
struct ProgressReporter {
    private let progress: @Sendable (TransferProgressUpdate) -> Void
    private var destinationIndex: CopyDestinationIndex?
    private var lastReport: ContinuousClock.Instant?
    private var completedCount = 0
    private var failedCount = 0
    private var updatedItems: [Int: FileJobItem] = [:]

    var hasVerifiedPrimaryCapture: Bool { destinationIndex?.verifiedPrimaryDirectory != nil }

    func completesNewPrimaryDirectory(_ itemIndices: [Int]) -> Bool {
        destinationIndex?.completesNewPrimaryDirectory(itemIndices) == true
    }

    init(job: FileJob, progress: @escaping @Sendable (TransferProgressUpdate) -> Void) {
        self.progress = progress
        if job.kind == .copy { destinationIndex = CopyDestinationIndex(job: job) }
    }

    mutating func report(_ job: FileJob, force: Bool = false) {
        let now = ContinuousClock.now
        guard force || (lastReport?.duration(to: now) ?? .zero) >= .milliseconds(150) else { return }
        let released = destinationIndex?.takeReleases()
        progress(TransferProgressUpdate(
            jobID: job.id,
            primary: destinationIndex?.primary ?? .empty,
            backup: destinationIndex?.backup ?? .empty,
            completedCount: completedCount, failedCount: failedCount, totalCount: job.items.count,
            verifiedPrimaryDirectory: destinationIndex?.verifiedPrimaryDirectory,
            newlyVerifiedPrimaryDirectories: released?.directories ?? [],
            releasedCaptureIDs: released?.reservations ?? [], releasedImages: released?.images ?? [],
            updatedItems: Array(updatedItems.values)
        ))
        updatedItems.removeAll(keepingCapacity: true)
        lastReport = now
    }

    mutating func record(_ job: FileJob, at index: Int, previousStatus: FileJobStatus) {
        let item = job.items[index]
        var primaryBecameReady = false
        if item.status != previousStatus {
            if item.status == .complete {
                completedCount += 1
                primaryBecameReady = destinationIndex?.complete(index) == true
            }
            if item.status == .failed { failedCount += 1 }
            if previousStatus == .failed { failedCount -= 1 }
        }
        updatedItems[index] = item
        report(job, force: primaryBecameReady || updatedItems.count >= 256)
    }

    mutating func reportCleanupIssue(_ job: FileJob, at index: Int) {
        updatedItems[index] = job.items[index]
        report(job, force: true)
    }

    mutating func finish(_ job: FileJob) -> CopyDestinations {
        report(job, force: true)
        return destinationIndex?.destinations ?? .empty
    }
}
