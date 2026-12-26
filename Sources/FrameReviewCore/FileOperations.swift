import CryptoKit
import Darwin
import Dispatch
import Foundation

public actor FileOperations {
    public typealias FaultInjection = @Sendable (FileJobItem, FileOperationCheckpoint) throws -> Void

    private nonisolated let queue = DispatchSerialQueue(label: "FrameReview.FileOperations", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    let journal: OperationJournal
    public nonisolated let historyReader: FileTransferHistoryReader
    let fault: FaultInjection
    let templateClock: @Sendable () -> (Date, TimeZone)
    private(set) var captureOneProtectedPaths: (exact: Set<String>, folded: Set<String>)?

    public init(
        journalURL: URL, captureOneProtectedSources: Set<URL>? = [], fault: @escaping FaultInjection = { _, _ in }
    ) throws {
        try self.init(journalURL: journalURL, templateClock: { (Date(), .current) },
                      captureOneProtectedSources: captureOneProtectedSources, fault: fault)
    }

    init(
        journalURL: URL, templateClock: @escaping @Sendable () -> (Date, TimeZone),
        captureOneProtectedSources: Set<URL>? = [],
        fault: @escaping FaultInjection = { _, _ in }
    ) throws {
        journal = try OperationJournal(url: journalURL)
        historyReader = FileTransferHistoryReader(journalURL: journalURL)
        self.fault = fault
        self.templateClock = templateClock
        captureOneProtectedPaths = captureOneProtectedSources.map(Self.captureOnePaths)
    }

    public func setCaptureOneProtectedSources(_ sources: Set<URL>) {
        captureOneProtectedPaths = Self.captureOnePaths(sources)
    }

    private static func captureOnePaths(_ sources: Set<URL>) -> (exact: Set<String>, folded: Set<String>) {
        let exact = Set(sources.lazy.filter(\.isFileURL).map { source in
            PhotoLibrary.identifierComponent(PhotoLibrary.resolvedMemberURL(source).path, caseSensitive: true)
        })
        return (exact, Set(exact.lazy.map { PhotoLibrary.identifierComponent($0, caseSensitive: false) }))
    }

    func checkCaptureOneProtectionAvailable() throws {
        guard captureOneProtectedPaths != nil else { throw FileOperationError.captureOneProtectionUnavailable }
    }

    func checkCaptureOneSource(_ source: URL, in folder: JobDirectory) throws {
        guard let protected = captureOneProtectedPaths else { throw FileOperationError.captureOneProtectionUnavailable }
        let paths = folder.caseSensitive ? protected.exact : protected.folded
        guard !paths.isEmpty else { return }
        let url = folder.url.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        let key = PhotoLibrary.identifierComponent(url.path, caseSensitive: folder.caseSensitive)
        if paths.contains(key) { throw FileOperationError.captureOneReferencedOriginal(source) }
    }

    public func persist(_ plan: FileJob) throws {
        try journal.insert(plan)
    }

    public func planCopy(
        groups: [[URL]], primary: URL, backup: URL? = nil, rename: RenameRecipe? = nil
    ) throws -> FileJob {
        let job = try previewCopy(groups: groups, primary: primary, backup: backup, rename: rename)
        try persist(job)
        return job
    }

    public func planRename(groups: [[URL]], recipe: RenameRecipe) throws -> FileJob {
        let job = try previewRename(groups: groups, recipe: recipe)
        try persist(job)
        return job
    }

    public func jobs() throws -> [FileJob] { try journal.list() }

    static func ingestSourceDigest(_ url: URL, version: IngestSourceFileVersion) throws -> String {
        let file = try ReadFile(url: url)
        var state = stat()
        guard fstat(file.descriptor, &state) == 0, IngestSourceFileVersion(state) == version else {
            throw FileOperationError.changed(url)
        }
        let digest = try file.consume(overlapHashing: true)
        guard try IngestSourceFileVersion.read(url) == version else { throw FileOperationError.changed(url) }
        return digest
    }

    /// Classifies sources independently of output naming and metadata conversion.
    public func ingestSourceHistory(
        for captures: [IngestSourceCapture], primary: URL?, backup: URL?, incremental: Bool
    ) throws -> [String: IngestSourceHistoryEntry] {
        var history: [String: IngestSourceHistoryEntry] = [:]
        var observed: [(capture: IngestSourceCapture, receipt: IngestSourceCaptureReceipt)] = []
        var sourceContexts: [URL: IngestSourceCaptureReceipt.SourceContext?] = [:]
        for capture in captures {
            try Task.checkCancellation()
            if sourceContexts[capture.sourceRoot] == nil {
                sourceContexts.updateValue(try IngestSourceCaptureReceipt.SourceContext(capture.sourceRoot),
                                           forKey: capture.sourceRoot)
            }
            let context = sourceContexts[capture.sourceRoot] ?? nil
            let receipt = try context.flatMap { try IngestSourceCaptureReceipt.capture(capture, context: $0) }
            history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: .new)
            if let receipt { observed.append((capture, receipt)) }
        }
        guard incremental, !observed.isEmpty else { return history }

        let records = try journal.ingestSourceRecords(for: observed.map(\.receipt.sourceKey))
        let outputIDs = Set(records.values.joined().flatMap(\.itemIDs))
        let outputs = try journal.ingestSourceOutputs(for: outputIDs)
        var withoutReceipt: [(capture: IngestSourceCapture, receipt: IngestSourceCaptureReceipt)] = []
        for (capture, receipt) in observed {
            try Task.checkCancellation()
            var match = IngestSourceHistoryMatch.new
            for record in records[receipt.sourceKey] ?? [] {
                try Task.checkCancellation()
                let items = record.itemIDs.compactMap { outputs[$0] }
                guard items.count == record.itemIDs.count, !items.isEmpty else { continue }
                let completed = Self.isCompletedIngestCapture(items)
                let hasSamples = record.receipt.members.contains(where: \.hasPartialFingerprint)
                let legacyInputs = hasSamples ? Self.legacyIngestSourceVersions(items) : nil
                let matches = receipt.matches(record.receipt) { legacyInputs?[$0.url.path]?.originalDigest }
                if !matches {
                    // An unfinished legacy job still owns its reviewed sources on the same route.
                    guard hasSamples, !completed,
                          Self.overlapsIngestRoute(record.route, items: items, primary: primary, backup: backup),
                          try Self.matchesLegacyIngestCapture(receipt, items, forRecovery: true) else { continue }
                }
                if completed {
                    match = .completed
                    break
                }
                if Self.overlapsIngestRoute(record.route, items: items, primary: primary, backup: backup) {
                    if match == .new { match = .incomplete(jobID: record.jobID) }
                }
            }
            if match != .new {
                history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: match)
            } else {
                withoutReceipt.append((capture, receipt))
            }
        }

        let completedPairs = try completedSplitHIFPairs(in: withoutReceipt)
        withoutReceipt.removeAll { capture, receipt in
            guard completedPairs.contains(capture.id) else { return false }
            history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: .completed)
            return true
        }
        guard !withoutReceipt.isEmpty else { return history }
        let legacyPaths = Set(withoutReceipt.flatMap { capture, receipt in
            capture.members.map(\.absoluteString) + receipt.members.map(\.url.absoluteString)
        })
        let legacy = try journal.legacyIngestSourceGroups(matching: legacyPaths)
        var promotions: [IngestJournalSourceRecord] = []
        for (capture, receipt) in withoutReceipt {
            try Task.checkCancellation()
            let candidates = receipt.members.lazy.compactMap { legacy[$0.url.path] }.first ?? []
            var match = IngestSourceHistoryMatch.new
            for candidate in candidates {
                try Task.checkCancellation()
                let completed = Self.isCompletedIngestCapture(candidate.items)
                let overlapsRoute = Self.overlapsIngestRoute(nil, items: candidate.items, primary: primary, backup: backup)
                guard completed || overlapsRoute,
                      try Self.matchesLegacyIngestCapture(receipt, candidate.items, forRecovery: !completed) else { continue }
                if completed {
                    try receipt.revalidate()
                    match = .completed
                    promotions.append(IngestJournalSourceRecord(jobID: candidate.jobID, group: candidate.group,
                                                               receipt: receipt, route: nil,
                                                               itemIDs: candidate.items.map(\.id)))
                    break
                }
                if match == .new { match = .incomplete(jobID: candidate.jobID) }
            }
            history[capture.id] = IngestSourceHistoryEntry(receipt: receipt, match: match)
        }
        try journal.promoteIngestSourceRecords(promotions)
        return history
    }

    /// A RAW and HIF once consumed two sequence numbers. Only a single job
    /// that verified both groups can account for the whole photo.
    private func completedSplitHIFPairs(
        in candidates: [(capture: IngestSourceCapture, receipt: IngestSourceCaptureReceipt)]
    ) throws -> Set<String> {
        let pairs = candidates.compactMap { capture, receipt in
            receipt.formerHIFGroups.map { (id: capture.id, raw: $0.raw, hif: $0.hif) }
        }
        guard !pairs.isEmpty else { return [] }
        let records = try journal.ingestSourceRecords(for: pairs.flatMap { [$0.raw.sourceKey, $0.hif.sourceKey] })
        guard !records.isEmpty else { return [] }
        let outputs = try journal.ingestSourceOutputs(for: Set(records.values.joined().flatMap(\.itemIDs)))
        func completedJobs(for receipt: IngestSourceCaptureReceipt) -> Set<UUID> {
            var jobs = Set<UUID>()
            for record in records[receipt.sourceKey] ?? [] where receipt.matches(record.receipt) {
                let items = record.itemIDs.compactMap { outputs[$0] }
                guard items.count == record.itemIDs.count, Self.isCompletedIngestCapture(items) else { continue }
                jobs.insert(record.jobID)
            }
            return jobs
        }
        var completed = Set<String>()
        for pair in pairs {
            try Task.checkCancellation()
            if !completedJobs(for: pair.raw).isDisjoint(with: completedJobs(for: pair.hif)) { completed.insert(pair.id) }
        }
        return completed
    }

    private static func isCompletedIngestCapture(_ items: [FileJobItem]) -> Bool {
        items.contains { $0.role == .primary } && items.allSatisfy { item in
            item.status == .complete && item.stageVerified != false
                && item.verifiedSHA256 != nil && (item.stageIdentity != nil || item.reviewedCopyOutput != nil)
        }
    }

    private static func overlapsIngestRoute(
        _ route: IngestSourceRoute?, items: [FileJobItem], primary: URL?, backup: URL?
    ) -> Bool {
        if let route { return route.overlaps(primary: primary, backup: backup) }
        let selected = [primary, backup].compactMap { $0 }
        return items.contains { item in
            selected.contains { IngestSourceRoute.pathsOverlap(item.destination.deletingLastPathComponent(), $0) }
        }
    }

    private static func legacyIngestSourceVersions(
        _ items: [FileJobItem]
    ) -> [String: (version: FileVersion, originalDigest: String?)]? {
        var inputs: [String: (version: FileVersion, originalDigest: String?)] = [:]
        func record(_ url: URL, version: FileVersion, digest: String? = nil) -> Bool {
            let path = url.resolvingSymlinksInPath().path
            if let previous = inputs[path] {
                guard previous.version == version,
                      previous.originalDigest == nil || digest == nil || previous.originalDigest == digest else { return false }
                inputs[path] = (version, previous.originalDigest ?? digest)
            } else {
                inputs[path] = (version, digest)
            }
            return true
        }
        func recordMetadata(_ sources: CopyMetadataSources) -> Bool {
            guard record(sources.image, version: sources.imageVersion) else { return false }
            if let version = sources.sidecarVersion, let sidecar = sources.sidecar {
                return record(sidecar, version: version)
            }
            return true
        }
        for item in items {
            if let generated = item.copyMetadata {
                guard recordMetadata(generated.sources) else { return nil }
            } else {
                let bytePreserving = item.copyImageMetadata == nil || item.metadataIssue?.isSkipped == true
                let digest = bytePreserving && item.status == .complete && item.stageVerified != false
                    ? item.verifiedSHA256 : nil
                guard record(item.source, version: item.sourceVersion, digest: digest) else { return nil }
                if let sources = item.copyImageMetadata?.metadataSources,
                   !recordMetadata(sources) { return nil }
            }
        }
        return inputs
    }

    private static func matchesLegacyIngestCapture(
        _ receipt: IngestSourceCaptureReceipt, _ items: [FileJobItem], forRecovery: Bool
    ) throws -> Bool {
        guard let inputs = legacyIngestSourceVersions(items), inputs.count == receipt.members.count else { return false }
        for member in receipt.members {
            try Task.checkCancellation()
            guard let prior = inputs[member.url.path], prior.version.byteCount == member.version.byteCount else { return false }
            let fileVersion = try FileVersion.read(member.url)
            if receipt.trustedLocalVersion || forRecovery, fileVersion == prior.version { continue }
            guard let expected = prior.originalDigest else { return false }
            if let digest = member.completeDigest {
                guard expected == digest else { return false }
                continue
            }
            let file = try ReadFile(url: member.url)
            guard file.version == fileVersion, try file.consume(overlapHashing: true) == expected else { return false }
            guard try IngestSourceFileVersion.read(member.url) == member.version else {
                throw FileOperationError.changed(member.url)
            }
        }
        return true
    }

    /// The primary output of the latest verified ingest of each source file, keyed by source path.
    /// A file counts only while its size and modification time still match the ingested copy, so
    /// a photo on a reformatted card that reuses an old path is treated as new.
    public func verifiedIngestOutputs(for sources: [URL]) throws -> [String: URL] {
        // The journal can spell a source differently from a scan, as /tmp and /private/tmp.
        let wanted = Dictionary(sources.flatMap { [($0.path, $0.path), ($0.resolvingSymlinksInPath().path, $0.path)] },
                                uniquingKeysWith: { first, _ in first })
        guard !wanted.isEmpty else { return [:] }
        var outputs: [String: (date: Date, url: URL)] = [:]
        var current: [String: FileVersion?] = [:]
        for job in try journal.ingestJobs() {
            for item in job.items where item.role == .primary && item.status == .complete && item.verifiedSHA256 != nil {
                guard let path = wanted[item.source.path] else { continue }
                try Task.checkCancellation()
                if let previous = outputs[path], previous.date >= job.createdAt { continue }
                let version: FileVersion?
                if let known = current[path] {
                    version = known
                } else {
                    version = try? FileVersion.readIfPresent(item.source)
                    current[path] = version
                }
                guard let version, version.byteCount == item.sourceVersion.byteCount,
                      version.modified == item.sourceVersion.modified else { continue }
                outputs[path] = (job.createdAt, item.destination)
            }
        }
        return outputs.mapValues(\.url)
    }

    public func jobSummaries() throws -> [FileJobSummary] { try journal.summaries(migrating: true) }

    /// Loads only unfinished jobs. Verified siblings within those jobs remain available for recovery.
    public func unfinishedJobs(kind: FileJobKind? = nil) throws -> [FileJob] {
        try journal.unfinished(kind: kind)
    }

    public func job(id: UUID) throws -> FileJob? { try journal.load(id) }

    public func run(jobID: UUID) throws -> FileJob {
        try runReportingProgress(jobID: jobID) { _ in }.job
    }

    /// Delivers the starting summary, coalesced item changes, and a final summary on successful return.
    /// Reports updates without retaining the full job between callbacks.
    public func runReportingProgress(
        jobID: UUID, stageBeforePublishing: Bool = false,
        progress: @escaping @Sendable (TransferProgressUpdate) -> Void
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        try run(jobID: jobID, progress: progress, stageBeforePublishing: stageBeforePublishing)
    }

    typealias VerifiedCopyCompletion = (index: Int, digest: String)

    func run(
        jobID: UUID, progress: @escaping @Sendable (TransferProgressUpdate) -> Void, historyReplay: Bool = false,
        stageBeforePublishing: Bool = false
    ) throws -> (job: FileJob, destinations: CopyDestinations) {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        guard var job = try journal.load(jobID) else { throw FileOperationError.unknownJob(jobID) }
        guard job.isHistoryReplay == historyReplay, !job.isManagedBatch, !job.items.isEmpty,
              job.items[0].started != true, job.items.allSatisfy({ $0.status == .pending && $0.stageIdentity == nil }) else {
            throw FileOperationError.invalidRecipe
        }
        if stageBeforePublishing {
            guard !historyReplay, (job.isPhotoCopy || job.kind == .rename),
                  job.items.allSatisfy({ $0.reviewedReplacement == nil }) else { throw FileOperationError.invalidRecipe }
            job.items[0].batchPublication = .applying
        }
        job.items[0].started = true
        try journal.update(job.items[0], jobID: jobID)
        let destinations: CopyDestinations
        do {
            destinations = try execute(&job, progress: progress)
            // Stop can arrive during the last publication. Keep its receipt,
            // but never launch a success-only follow-up for a stopped command.
            if job.isComplete { try Task.checkCancellation() }
        } catch {
            try sealInterruptedBatch(&job, ending: error is CancellationError && job.failedCount == 0 ? .stopped : .failed)
            try resolveIngestInspections(with: job)
            throw error
        }
        if !job.isComplete { try sealInterruptedBatch(&job, ending: .failed) }
        try resolveIngestInspections(with: job)
        return (job, job.isComplete ? destinations : job.copyDestinations)
    }

    func execute(
        _ job: inout FileJob, progress: @escaping @Sendable (TransferProgressUpdate) -> Void
    ) throws -> CopyDestinations {
        var reporter = ProgressReporter(job: job, progress: progress)
        reporter.report(job, force: true)
        var captures = DestinationCaptureIndex(items: job.items)

        switch job.kind {
        case .copy:
            // Each source, including a transformed sidecar, is consumed once across destinations.
            func copyInput(_ item: FileJobItem) -> CopyInputKey {
                item.copyMetadata == nil ? .original(item.source) : .templatedSidecar(item.group)
            }
            let bySource = Dictionary(grouping: job.items.indices) { copyInput(job.items[$0]) }
            let inputs = job.items.indices.compactMap { index -> [Int]? in
                guard let indexes = bySource[copyInput(job.items[index])], indexes.first == index else { return nil }
                return indexes
            }
            var copyDirectories: [URL: JobDirectory] = [:]
            var reviewedCompletions: [VerifiedCopyCompletion] = []
            var publishedCompletions: [VerifiedCopyCompletion] = []
            var nextCompletionFlush = ContinuousClock.now.advanced(by: .milliseconds(150))
            do {
                for (position, indexes) in inputs.enumerated() {
                    try Task.checkCancellation()
                    let index = indexes[0]
                    let item = job.items[index]
                    if indexes.count == 1, let reviewed = item.reviewedCopyOutput {
                        try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                        do {
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            try verifyReviewedCopy(index, reviewed: reviewed, in: job, folder: folder, captures: &captures)
                        } catch {
                            try finishCopyCompletions(&reviewedCompletions, in: &job, reporter: &reporter)
                            try recordFailure(error, stage: .verifyCopy, at: index, in: &job, reporter: &reporter)
                            break
                        }
                        reviewedCompletions.append((index, reviewed.digest))
                        if reviewedCompletions.count == 32 {
                            try finishCopyCompletions(&reviewedCompletions, in: &job, reporter: &reporter)
                        }
                        continue
                    }
                    try finishCopyCompletions(&reviewedCompletions, in: &job, reporter: &reporter)
                    copyDirectories.removeAll(keepingCapacity: true)
                    // A generated sidecar can sit between successive reads from the card.
                    let nextInput = job.isIngest ? inputs.dropFirst(position + 1).prefix(2)
                        .map { job.items[$0[0]] }.first { !$0.isIngestTemplateSidecar } : nil
                    try runCopies(indexes, in: &job, captures: &captures, reporter: &reporter,
                                  publishedCompletions: &publishedCompletions,
                                  nextInput: nextInput)
                    // Commit a newly cullable ingest folder before starting the next input.
                    if publishedCompletions.count >= 32 || ContinuousClock.now >= nextCompletionFlush
                        || (job.isIngest && reporter.completesNewPrimaryDirectory(publishedCompletions.map(\.index))) {
                        try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                        nextCompletionFlush = .now.advanced(by: .milliseconds(150))
                    }
                    if indexes.contains(where: { job.items[$0].status == .failed }) { break }
                }
                try finishCopyCompletions(&reviewedCompletions, in: &job, reporter: &reporter)
                // Manual Copy verifies every hidden stage before publishing the first new file.
                if job.isManagedBatch && job.failedCount == 0 {
                    for (index, item) in job.items.enumerated() {
                        do {
                            try Task.checkCancellation()
                            try item.checkPhotoCopySourceVersion()
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            if let reviewed = item.reviewedCopyOutput {
                                guard try folder.version(item.destination.lastPathComponent) == reviewed.version else {
                                    throw FileOperationError.changed(item.destination)
                                }
                            } else {
                                guard let stage = item.batchStageVersion, try folder.version(item.stageName) == stage,
                                      try !folder.contains(item.destination.lastPathComponent) else {
                                    throw FileOperationError.changed(item.destination)
                                }
                            }
                        } catch {
                            try recordFailure(error, stage: .publishCopy, at: index, in: &job, reporter: &reporter)
                            throw error
                        }
                    }
                    for index in job.items.indices where job.items[index].reviewedCopyOutput == nil {
                        do {
                            try Task.checkCancellation()
                            let item = job.items[index]
                            guard let stage = item.batchStageVersion else { throw FileOperationError.unverified(item.destination) }
                            let folder = try validatedCopyDirectory(for: item, using: &copyDirectories)
                            try publishCopy(index, in: &job, folder: folder, verifiedVersion: stage, captures: &captures)
                            try markComplete(index, in: &job, reporter: &reporter)
                        } catch {
                            try recordFailure(error, stage: .publishCopy, at: index, in: &job, reporter: &reporter)
                            throw error
                        }
                    }
                }
            } catch is CancellationError {
                try finishCopyCompletions(&reviewedCompletions, in: &job, reporter: &reporter)
                try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
                throw CancellationError()
            }
            try finishCopyCompletions(&publishedCompletions, in: &job, reporter: &reporter)
        case .rename:
            let groups = Dictionary(grouping: job.items.indices, by: { job.items[$0].group })
            var captureOneCatalogs: [URL: Bool] = [:]
            for (_, indexes) in groups.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                try runRenames(indexes, in: &job, captures: &captures, reporter: &reporter,
                               captureOneCatalogs: &captureOneCatalogs)
                if indexes.contains(where: { job.items[$0].status == .failed }) { break }
            }
        }
        return reporter.finish(job)
    }

}
