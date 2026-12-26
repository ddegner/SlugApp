import Darwin
import Foundation

public enum ExportDraftStatus: String, Codable, Sendable {
    case requested, saved, unconfirmed
}

public struct ExportJobRecord: Codable, Identifiable, Sendable {
    public let manifest: ExportJobManifest
    public let exporterName: String
    public let createdAt: Date
    public let stagingIdentity: String
    public internal(set) var preparedCopies: ExportPreparedCopiesOwnership? = nil
    public internal(set) var revision = 0
    public internal(set) var outcomes: [ExportCaptureResult] = []
    public internal(set) var shareURL: String?
    public internal(set) var shareURLs: [String]?
    public internal(set) var expectsShareURL: Bool?
    public internal(set) var draftStatus: ExportDraftStatus?
    public internal(set) var galleryURL: String?
    public internal(set) var catalogPath: String?
    public internal(set) var values: [String: String]?
    public internal(set) var batchID: UUID?
    // Stored atomically with the first receipt until the command settles.
    // Older records have no plan and can still be inspected individually.
    var openBatch: [ExportBatch.Target]?
    // A later group can identify a missing plan owner without duplicating the plan.
    var firstGroupID: UUID?
    enum BatchDecision: Codable, Sendable {
        case stopped
        case failed(String)
    }
    var batchDecision: BatchDecision?
    public internal(set) var runnerReturned = false
    public internal(set) var stoppedBeforeLaunch = false
    public internal(set) var refusedBeforeLaunch: Bool? = nil
    public internal(set) var interruptedOnQuit: Bool? = nil
    public internal(set) var cooperativeStopRequested: Bool? = nil
    public internal(set) var runnerIssue: String?
    public internal(set) var message: String?
    // Read older logs without resuming their work or modifying their files.
    var retry: ExportRetryRegistration? = nil

    init(manifest: ExportJobManifest, exporterName: String, createdAt: Date, stagingIdentity: String,
         preparedCopies: ExportPreparedCopiesOwnership? = nil) {
        self.manifest = manifest
        self.exporterName = exporterName
        self.createdAt = createdAt
        self.stagingIdentity = stagingIdentity
        self.preparedCopies = preparedCopies
    }

    public var id: UUID { manifest.jobID }
    /// The receipt and command share an ID only for a single destination.
    public var commandID: UUID { batchID ?? id }
    public var accepted: Int { outcomes.count { $0.status == .accepted } }
    public var failed: Int { outcomes.count { $0.status == .failed } }
    public var pending: Int { manifest.captures.count - accepted - failed }
    public var failureReason: String? { message ?? runnerIssue }
    public var allCapturesAccepted: Bool {
        runnerReturned && !stoppedBeforeLaunch && failureReason == nil
            && pending == 0 && failed == 0 && accepted > 0
    }

    public var hasConfirmedDelivery: Bool {
        allCapturesAccepted && cooperativeStopRequested != true && interruptedOnQuit != true
    }

    public var groupOutcome: OperationOutcome {
        if failed > 0 || refusedBeforeLaunch == true { return .failed }
        if stoppedBeforeLaunch { return .unattempted }
        return allCapturesAccepted ? .verified : .uncertain
    }

    public func outcome(for result: ExportCaptureResult?) -> OperationOutcome {
        switch result?.status {
        case .accepted: .verified
        case .failed: .failed
        // Older plugins could leave pending after losing an acknowledgment.
        case .pending, nil: stoppedBeforeLaunch ? .unattempted : .uncertain
        }
    }

    fileprivate var needsLogAttention: Bool {
        openBatch != nil || (!stoppedBeforeLaunch && (!runnerReturned || pending > 0 || failed > 0 || failureReason != nil))
    }

    public var deliveryUnknown: Bool {
        !stoppedBeforeLaunch && pending > 0
    }

    fileprivate mutating func merge(_ result: ExportJobResult) {
        var byID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
        for entry in result.captures where byID[entry.id]?.status != .accepted {
            byID[entry.id] = entry
        }
        outcomes = manifest.captures.compactMap { byID[$0.id] }
        if accepted == manifest.captures.count {
            if shareURL == nil, shareURLs == nil, result.outputIssue == nil {
                shareURL = result.validatedShareURL
                shareURLs = result.validatedShareURLs(for: manifest)
            }
            if galleryURL == nil { galleryURL = result.validatedGalleryURL }
            if catalogPath == nil { catalogPath = result.validatedCatalogPath }
            if let additions = result.validatedValues {
                let combined = (values ?? [:]).merging(additions) { old, _ in old }
                if combined.count <= 64 { values = combined }
            }
        }
    }

}

public actor ExportJobStore {
    public nonisolated let jobsRoot: URL
    nonisolated private let records: URL

    public init(root: URL) {
        jobsRoot = root.appending(path: "Jobs", directoryHint: .isDirectory)
        records = root.appending(path: "Records", directoryHint: .isDirectory)
    }

    public nonisolated func jobDirectory(_ id: UUID) -> URL {
        jobsRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public func register(
        _ manifest: ExportJobManifest, exporterName: String, expectedStagingIdentity: String? = nil,
        preparedCopies: ExportPreparedCopiesOwnership? = nil, batchID: UUID? = nil, expectsShareURL: Bool? = nil,
        openBatch: [ExportBatch.Target]? = nil
    ) throws -> ExportJobRecord {
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withRecordsLock { lock in
            let identity = try withJob(manifest.jobID, matching: expectedStagingIdentity) { _, identity in identity }
            var record = ExportJobRecord(manifest: manifest, exporterName: exporterName, createdAt: Date(),
                                         stagingIdentity: identity, preparedCopies: preparedCopies)
            guard !FileManager.default.fileExists(atPath: recordURL(record.id).path) else { throw CocoaError(.fileWriteFileExists) }
            record.batchID = batchID ?? manifest.batchID
            record.expectsShareURL = expectsShareURL
            if let first = openBatch?.first {
                if first.id == record.id { record.openBatch = openBatch }
                else { record.firstGroupID = first.id }
            }
            do { try save(record, in: lock) }
            catch {
                if let written = try? load(record.id), written.stagingIdentity == identity {
                    try? FileManager.default.removeItem(at: recordURL(record.id))
                }
                throw error
            }
            return record
        }
    }

    /// Most endings follow directly from the receipts. A scheduling failure
    /// or a local Stop can leave only accepted receipts and unsent targets.
    public func recordBatchDecision(_ result: ExportBatch.Result) throws {
        guard let firstID = result.records.first?.id,
              result.stopped || result.problem != nil else { return }
        try withRecordsLock { lock in
            var first = try load(firstID)
            guard first.commandID == result.id, first.openBatch != nil else { throw CocoaError(.fileReadCorruptFile) }
            first.batchDecision = result.problem.map(ExportJobRecord.BatchDecision.failed) ?? .stopped
            first.revision += 1
            try save(first, in: lock)
        }
    }

    /// Retire the plan only after its terminal report is durable. Keep every
    /// individual receipt, including a partial or unconfirmed handoff.
    public func finishBatchReport(_ result: ExportBatch.Result) throws -> ExportJobRecord? {
        guard let firstID = result.records.first?.id else { return nil }
        return try withRecordsLock { lock in
            var first = try load(firstID)
            guard first.commandID == result.id, first.openBatch != nil else { return nil }
            first.openBatch = nil
            first.batchDecision = nil
            first.revision += 1
            try save(first, in: lock)
            return first
        }
    }

    @concurrent public nonisolated func recent(includingActionable: Bool = false) async throws -> [ExportJobRecord] {
        try await receiptIndex(includingActionable: includingActionable).recent
    }

    /// The picker stays short. Older receipts remain addressable from their Log rows.
    @concurrent public nonisolated func receiptIndex(includingActionable: Bool) async throws
        -> (recent: [ExportJobRecord], ids: Set<UUID>) {
        let sorted = try recordIDsNewestFirst()
        let recentLimit = 20
        let candidates = includingActionable ? sorted[...] : sorted.prefix(recentLimit)
        let recent: [ExportJobRecord] = try candidates.enumerated().compactMap { index, id in
            try Task.checkCancellation()
            guard let record = try? load(id), index < recentLimit || record.needsLogAttention else { return nil }
            return record
        }
        return (recent, Set(sorted))
    }

    /// Last registered receipt for each interrupted command. Between groups
    /// this receipt may itself be complete.
    public func interrupted(before launch: Date) throws -> [ExportJobRecord] {
        try interruptedCommands(before: launch).compactMap { $0.records.last }
    }

    public func interruptedCommands(before launch: Date) throws -> [ExportBatch.Result] {
        try pendingReports(before: launch).filter { !$0.isSuccessful }
    }

    /// Reopen receipts left by the previous process without repeating a handoff,
    /// inferring process exit, or releasing files still in another app's custody.
    /// A completed batch can still need its final report or plan cleanup.
    /// A caller handling a damaged command can continue inspecting independent plans.
    public func pendingReports(
        before launch: Date,
        onFailure: @Sendable (_ command: UUID, _ receipt: UUID, _ error: any Error) throws -> Void = { _, _, error in throw error }
    ) throws -> [ExportBatch.Result] {
        let ids = try recordIDsNewestFirst()
        let registered = Set(ids)
        var candidates: [UUID: ExportJobRecord] = [:]
        var unreadable: [UUID: any Error] = [:]
        var ownerCommands: [UUID: UUID] = [:]
        for id in ids {
            try Task.checkCancellation()
            let saved: ExportJobRecord
            do { saved = try load(id) }
            catch { unreadable[id] = error; continue }
            guard saved.createdAt < launch, saved.retry == nil else { continue }
            let command = saved.commandID
            if let first = saved.firstGroupID {
                ownerCommands[first] = command
                if !registered.contains(first) {
                    unreadable[first] = ExportProtocolError.invalidResult(
                        "The first export record is missing. Check the destinations before exporting again."
                    )
                    continue
                }
            }
            if saved.openBatch != nil || (!saved.runnerReturned && !saved.stoppedBeforeLaunch && candidates[command] == nil) {
                candidates[command] = saved
            }
        }
        // A readable plan reports any damaged children during inspection. If its
        // first record is unreadable, don't mistake a later child for the plan.
        if !unreadable.isEmpty {
            for first in candidates.values {
                for target in first.openBatch ?? [] { unreadable[target.id] = nil }
            }
            for (id, error) in unreadable {
                // A sibling's local receipt survives even when the exporter
                // has no readable manifest or its protocol predates batch IDs.
                let command = ownerCommands[id] ?? stagedBatchID(id) ?? id
                if let child = candidates[command], child.batchID == command, child.openBatch == nil {
                    candidates[command] = nil
                }
                try onFailure(command, id, error)
            }
        }
        func inspect(_ command: UUID, first: ExportJobRecord, inspecting receipt: inout UUID) throws -> ExportBatch.Result {
            let targets = first.openBatch ?? [.init(id: first.id, destination: first.manifest.destination)]
            guard targets.first?.id == first.id, Set(targets.map(\.id)).count == targets.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var result = ExportBatch.Result(id: command, targets: targets)
            for (index, target) in targets.enumerated() {
                try Task.checkCancellation()
                receipt = target.id
                guard registered.contains(target.id) else {
                    if try hasHandoffEvidence(target.id) {
                        throw ExportProtocolError.invalidResult(
                            "The export record for \(target.destination) is missing. Check the destination before exporting again."
                        )
                    }
                    continue
                }
                let child = target.id == first.id ? first : try load(target.id)
                // Never count a missing receipt in the middle of a plan as an unsent group.
                guard index == result.records.count, child.batchID == first.batchID,
                      child.manifest.destination == target.destination, child.retry == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let settled = child.runnerReturned || child.stoppedBeforeLaunch
                result.records.append(settled ? child : try reconcile(child.id))
            }
            switch first.batchDecision {
            case .stopped: result.stopped = true
            case .failed(let reason): result.problem = reason
            case nil:
                if let last = result.records.last {
                    result.stopped = (last.stoppedBeforeLaunch && last.refusedBeforeLaunch != true)
                        || (last.runnerReturned && (last.cooperativeStopRequested == true || last.interruptedOnQuit == true))
                }
            }
            return result
        }
        return try candidates.compactMap { command, first in
            var receipt = first.id
            do { return try inspect(command, first: first, inspecting: &receipt) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try onFailure(command, receipt, error)
                return nil
            }
        }
    }

    /// Only a hint for reporting a damaged record. A manifest cannot prove delivery.
    private func stagedBatchID(_ id: UUID) -> UUID? {
        try? withJob(id) { directory, _ -> UUID? in
            let data = try Self.readFile(openat(directory, "manifest.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC),
                                         maximum: ExportProtocol.maximumEncodedBytes)
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: data)
            return manifest.jobID == id ? manifest.batchID : nil
        }
    }

    /// All groups are staged up front. Only a registered group can receive a
    /// result or a stop signal. Neither can safely be reported as unsent.
    private func hasHandoffEvidence(_ id: UUID) throws -> Bool {
        do {
            return try withJob(id) { directory, _ in
                var state = stat()
                for name in ["result.json", "stop"] {
                    if fstatat(directory, name, &state, AT_SYMLINK_NOFOLLOW) == 0 { return true }
                    guard errno == ENOENT else { throw Self.posixError() }
                }
                return false
            }
        } catch let error as POSIXError where error.code == .ENOENT { return false }
    }

    private nonisolated func recordIDsNewestFirst() throws -> [UUID] {
        guard FileManager.default.fileExists(atPath: records.path) else { return [] }
        let dates: Set<URLResourceKey> = [.creationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: Array(dates),
                                                                  options: [.skipsHiddenFiles])
        return entries.compactMap { file -> (UUID, Date)? in
            guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else {
                return nil
            }
            return (id, (try? file.resourceValues(forKeys: dates).creationDate) ?? .distantPast)
        }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.uuidString < $1.0.uuidString
        }.map(\.0)
    }

    public func record(_ id: UUID) throws -> ExportJobRecord { try load(id) }

    public func reconcile(_ id: UUID, runnerReturned: Bool = false, runnerIssue: String? = nil) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            // The runner's return seals the record. Opening history never imports
            // late files or changes the delivery decision for a finished job.
            guard !record.stoppedBeforeLaunch, !record.runnerReturned, record.retry == nil else { return record }
            record.runnerReturned = runnerReturned
            if let runnerIssue { record.runnerIssue = runnerIssue }
            do {
                let receipt = try withJob(id, matching: record.stagingIdentity) { directory, _ in
                    try Self.readReceipt(in: directory, for: record.manifest)
                }
                record.merge(receipt)
                record.message = receipt.validatedOutputIssue ?? record.runnerIssue
                if record.message == nil, (receipt.shareURL != nil && receipt.validatedShareURL == nil) ||
                    (receipt.shareURLs != nil && record.shareURLs == nil) {
                    record.message = "The plugin returned an invalid sharing link."
                } else if record.message == nil, receipt.hasInvalidOutputs {
                    record.message = "The plugin returned an invalid optional result."
                } else if record.message == nil, runnerReturned, record.expectsShareURL == true,
                          record.accepted == record.manifest.captures.count, record.shareURL == nil, record.shareURLs == nil {
                    record.message = "Photos uploaded. No sharing link was confirmed."
                }
            } catch let error as POSIXError where error.code == .ENOENT {
                record.message = record.runnerIssue ?? record.message
            } catch {
                record.message = "Could not read the export result. \(error.localizedDescription)"
            }
            record.revision += 1
            try save(record, in: lock)
            // Only release the current job's owned staging area once its process has exited.
            if record.runnerReturned, record.preparedCopies != nil || record.pending == 0 {
                try? withJob(id, matching: record.stagingIdentity) { directory, _ in
                    Self.removePreparedFiles(record, from: directory)
                }
            }
            return record
        }
    }

    public func finishBeforeLaunch(_ id: UUID, message: String, refused: Bool = false) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard !record.runnerReturned, record.retry == nil else {
                throw ExportProtocolError.invalidResult("The export already started.")
            }
            record.stoppedBeforeLaunch = true
            record.refusedBeforeLaunch = refused ? true : nil
            record.message = message
            record.revision += 1
            try save(record, in: lock)
            try? withJob(id, matching: record.stagingIdentity) { directory, _ in
                Self.removePreparedFiles(record, from: directory)
            }
            return record
        }
    }

    @discardableResult
    public func requestStop(_ id: UUID, interruptingForQuit: Bool = false) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            // A Stop can race the runner's return while the parent is still
            // reporting. Never change a sealed receipt or signal an exited plugin.
            guard !record.stoppedBeforeLaunch, !record.runnerReturned else { return record }
            try withJob(id, matching: record.stagingIdentity) { directory, _ in
                if interruptingForQuit, record.interruptedOnQuit != true {
                    record.interruptedOnQuit = true
                    record.revision += 1
                    try save(record, in: lock)
                }
                let marker = openat(directory, "stop", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if marker >= 0 {
                    close(marker)
                } else {
                    guard errno == EEXIST else { throw Self.posixError() }
                    var state = stat()
                    guard fstatat(directory, "stop", &state, AT_SYMLINK_NOFOLLOW) == 0,
                          state.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.ESTALE) }
                }
                if !interruptingForQuit, record.cooperativeStopRequested != true {
                    try Self.synchronize(directory)
                    record.cooperativeStopRequested = true
                    record.revision += 1
                    try save(record, in: lock)
                }
            }
            return record
        }
    }

    private nonisolated func withJob<T>(_ id: UUID, matching expected: String? = nil, _ action: (Int32, String) throws -> T) throws -> T {
        let root = open(jobsRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError() }
        defer { close(root) }
        let job = openat(root, id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard job >= 0 else { throw Self.posixError() }
        defer { close(job) }
        let identity = try Self.directoryIdentity(job)
        guard expected == nil || expected == identity else { throw POSIXError(.ESTALE) }
        return try action(job, identity)
    }

    /// Reserve the one draft action before starting the external draft service.
    public func updateDraft(_ id: UUID, link: String, status: ExportDraftStatus) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard record.finishedLink == link, record.draftStatus == (status == .requested ? nil : .requested) else {
                throw ExportProtocolError.invalidResult("Check the existing draft in iCloud.")
            }
            record.draftStatus = status
            record.revision += 1
            try save(record, in: lock)
            return record
        }
    }

    private nonisolated func withRecordsLock<T>(_ action: (Int32) throws -> T) throws -> T {
        let lock = open(records.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Self.posixError() }
        defer { close(lock) }
        try Self.lock(lock)
        return try action(lock)
    }

    private static func lock(_ descriptor: Int32) throws {
        while flock(descriptor, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw posixError()
        }
    }

    private static func readReceipt(in directory: Int32, for manifest: ExportJobManifest) throws -> ExportJobResult {
        let data = try readFile(openat(directory, "result.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC),
                                maximum: ExportProtocol.maximumEncodedBytes)
        let result = try JSONDecoder().decode(ExportJobResult.self, from: data)
        try result.validateDelivery(against: manifest)
        return result
    }

    private static func directoryIdentity(_ descriptor: Int32) throws -> String {
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw posixError() }
        return "\(state.st_dev):\(state.st_ino):\(state.st_birthtimespec.tv_sec):\(state.st_birthtimespec.tv_nsec)"
    }

    private static func removePreparedFiles(_ record: ExportJobRecord, from directory: Int32) {
        let files = openat(directory, "files", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard files >= 0 else { return }
        defer { close(files) }
        if let ownership = record.preparedCopies, (try? directoryIdentity(files)) != ownership.filesDirectory { return }
        for capture in record.manifest.captures {
            let name = capture.id.uuidString
            let folder = openat(files, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { continue }
            if let ownership = record.preparedCopies {
                guard let expected = ownership.captureDirectories[name], (try? directoryIdentity(folder)) == expected else {
                    close(folder)
                    continue
                }
            }
            for file in capture.files {
                let components = file.path.utf8.split(separator: 47, omittingEmptySubsequences: false)
                guard components.count == 3, components[0].elementsEqual("files".utf8),
                      components[1].elementsEqual(name.utf8) else { continue }
                let leaf = String(decoding: components[2], as: UTF8.self)
                guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.utf8.contains(0) else { continue }
                unlinkat(folder, leaf, 0)
            }
            close(folder)
            unlinkat(files, name, AT_REMOVEDIR)
        }
        unlinkat(directory, "files", AT_REMOVEDIR)
    }

    private nonisolated func load(_ id: UUID) throws -> ExportJobRecord {
        let file = open(recordURL(id).path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        let record = try JSONDecoder().decode(ExportJobRecord.self, from: Self.readFile(file, maximum: Self.recordLimit))
        guard record.id == id else { throw CocoaError(.fileReadCorruptFile) }
        let hasOutputs = record.shareURL != nil || record.shareURLs != nil || record.galleryURL != nil || record.catalogPath != nil || record.values != nil
        if !record.outcomes.isEmpty || hasOutputs {
            let result = ExportJobResult(protocolVersion: record.manifest.protocolVersion, jobID: id,
                                         extensionIdentifier: record.manifest.extensionIdentifier,
                                         captures: record.outcomes, shareURL: record.shareURL, shareURLs: record.shareURLs,
                                         galleryURL: record.galleryURL, catalogPath: record.catalogPath, values: record.values)
            try result.validate(against: record.manifest)
            guard !hasOutputs || (!record.manifest.captures.isEmpty && record.accepted == record.manifest.captures.count) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return record
    }

    private nonisolated func recordURL(_ id: UUID) -> URL { records.appending(path: "\(id.uuidString).json") }

    // A record contains the manifest, reconciled outcomes, and staging ownership.
    private static let recordLimit = ExportProtocol.maximumEncodedBytes * 4 + 1024 * 1024

    private func save(_ record: ExportJobRecord, in lock: Int32) throws {
        let file = recordURL(record.id)
        // Persist the job state before an external helper can start.
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= Self.recordLimit else { throw ExportProtocolError.invalidResult("The local export record is too large.") }
        try bytes.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.creationDate: record.createdAt], ofItemAtPath: file.path)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
        try Self.synchronize(lock)
    }

    private static func readFile(_ descriptor: Int32, maximum: Int) throws -> Data {
        guard descriptor >= 0 else { throw posixError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximum else { throw CocoaError(.fileReadCorruptFile) }
        let data = try file.read(upToCount: maximum + 1) ?? Data()
        guard data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private static func synchronize(_ descriptor: Int32) throws {
        while fsync(descriptor) != 0 {
            if errno != EINTR { throw posixError() }
        }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

public extension ExportJobRecord {
    var finishedLinks: [String] {
        guard hasConfirmedDelivery else { return [] }
        return shareURLs ?? shareURL.map { [$0] } ?? []
    }

    var finishedLink: String? {
        let links = finishedLinks
        return links.count == 1 ? links[0] : nil
    }

    var deliveryFolder: String {
        values?["folder"] ?? manifest.destination
    }
}
