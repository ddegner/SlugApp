import CryptoKit
import Darwin
import Foundation
import FrameReviewCore

struct ExportJobRecord: Codable, Identifiable, Sendable {
    let manifest: ExportJobManifest
    let exporterName: String
    let createdAt: Date
    let stagingIdentity: String
    var revision = 0
    var outcomes: [ExportCaptureResult] = []
    var runnerReturned = false
    var stoppedBeforeLaunch = false
    var refusedBeforeLaunch: Bool? = nil
    var interruptedOnQuit: Bool? = nil
    var cooperativeStopRequested: Bool? = nil
    var runnerIssue: String?
    var runnerIssueFromRetry: Bool? = nil
    var message: String?
    var retry: ExportRetryRegistration? = nil
    var retryReceiptValid: Bool? = nil
    var retryReceiptDigest: Data? = nil

    var id: UUID { manifest.jobID }
    var accepted: Int { outcomes.count { $0.status == .accepted } }
    var failed: Int { outcomes.count { $0.status == .failed } }
    var pending: Int { manifest.captures.count - accepted - failed }
    var canRetry: Bool {
        retry?.plugin.hasRetryProof == true && runnerReturned && !stoppedBeforeLaunch && interruptedOnQuit != true &&
            accepted < manifest.captures.count && retryReceiptValid == true
    }

    var logJob: JobLogSnapshot.Job {
        .init(id: id, workflow: .export, date: createdAt, destination: exporterName)
    }

    fileprivate var hasPendingLogAction: Bool {
        guard !stoppedBeforeLaunch, interruptedOnQuit != true else { return false }
        if !runnerReturned { return true }
        return pending > 0 || (retry?.plugin.hasRetryProof == true && accepted < manifest.captures.count)
    }

    func hasUnconfirmedExporterExit(activeJobID: UUID?) -> Bool {
        !runnerReturned && !stoppedBeforeLaunch && activeJobID != id
    }

    fileprivate mutating func merge(_ result: ExportJobResult) {
        var byID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
        for entry in result.captures where byID[entry.id]?.status != .accepted {
            byID[entry.id] = entry
        }
        outcomes = manifest.captures.compactMap { byID[$0.id] }
    }

    fileprivate func receiptPreservesAccepted(_ result: ExportJobResult) -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: result.captures.map { ($0.id, $0) })
        return outcomes.allSatisfy { $0.status != .accepted || byID[$0.id] == $0 }
    }
}

actor ExportJobStore {
    nonisolated let jobsRoot: URL
    nonisolated private let records: URL

    init(root: URL) {
        jobsRoot = root.appending(path: "Jobs", directoryHint: .isDirectory)
        records = root.appending(path: "Records", directoryHint: .isDirectory)
    }

    nonisolated func jobDirectory(_ id: UUID) -> URL {
        jobsRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func register(
        _ manifest: ExportJobManifest, exporterName: String, expectedStagingIdentity: String? = nil,
        retry: ExportRetryRegistration? = nil
    ) throws -> ExportJobRecord {
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withRecordsLock { lock in
            let identity = try withJob(manifest.jobID, matching: expectedStagingIdentity) { _, identity in identity }
            let record = ExportJobRecord(manifest: manifest, exporterName: exporterName, createdAt: Date(),
                                         stagingIdentity: identity, retry: retry)
            guard !FileManager.default.fileExists(atPath: recordURL(record.id).path) else { throw CocoaError(.fileWriteFileExists) }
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

    @concurrent nonisolated func recent() async throws -> [ExportJobRecord] {
        try recordIndex(includingActionable: false) { $0 }
    }

    @concurrent nonisolated func jobsForLog() async throws -> [JobLogSnapshot.Job] {
        try recordIndex(includingActionable: true) { $0.logJob }
    }

    private nonisolated func recordIndex<Entry>(
        includingActionable: Bool, entryFor: (ExportJobRecord) -> Entry
    ) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: records.path) else { return [] }
        let dates: Set<URLResourceKey> = [.creationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: Array(dates),
                                                                  options: [.skipsHiddenFiles])
        let sorted = entries.compactMap { file -> (UUID, Date)? in
            guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else {
                return nil
            }
            return (id, (try? file.resourceValues(forKeys: dates).creationDate) ?? .distantPast)
        }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.uuidString < $1.0.uuidString
        }
        let recentLimit = 20
        let candidates = includingActionable ? sorted[...] : sorted.prefix(recentLimit)
        return try candidates.enumerated().compactMap { index, entry in
            try Task.checkCancellation()
            guard let record = try? load(entry.0), index < recentLimit || record.hasPendingLogAction else { return nil }
            return entryFor(record)
        }
    }

    func record(_ id: UUID) throws -> ExportJobRecord { try load(id) }

    func reconcile(_ id: UUID, runnerReturned: Bool = false, runnerIssue: String? = nil) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard !record.stoppedBeforeLaunch else { return record }
            record.runnerReturned = record.runnerReturned || runnerReturned
            if let runnerIssue {
                record.runnerIssue = runnerIssue
                record.runnerIssueFromRetry = record.retryReceiptDigest != nil ? true : nil
            }
            if runnerReturned { record.retryReceiptDigest = nil }
            if record.retry != nil { record.retryReceiptValid = false }
            do {
                let receipt = try withJob(id, matching: record.stagingIdentity) { directory, _ in
                    try Self.readReceipt(in: directory, for: record.manifest)
                }
                if record.retry != nil, !record.receiptPreservesAccepted(receipt.result) {
                    record.message = "The receipt changed or omitted previously accepted entries. Restore them, then choose Check Result."
                } else {
                    if record.retry != nil { record.retryReceiptValid = true }
                    record.merge(receipt.result)
                    let showRunnerIssue = record.runnerIssueFromRetry == true
                        ? record.accepted < record.manifest.captures.count
                        : record.pending > 0
                    record.message = showRunnerIssue ? record.runnerIssue : nil
                }
            } catch let error as POSIXError where error.code == .ENOENT {
                record.message = record.runnerIssue ?? record.message
            } catch {
                record.message = "Could not read the export result. \(error.localizedDescription)"
            }
            record.revision += 1
            try save(record, in: lock)
            let fullyAccepted = record.accepted == record.manifest.captures.count &&
                (record.retry == nil || record.retryReceiptValid == true)
            if record.runnerReturned, record.interruptedOnQuit == true || fullyAccepted {
                try? withJob(id, matching: record.stagingIdentity) { directory, _ in
                    Self.removePreparedFiles(record.manifest.captures, from: directory)
                }
            }
            return record
        }
    }

    func beginRetry(_ id: UUID, plugin: ExportPluginIdentity) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard record.canRetry, record.retry?.plugin == plugin else { throw RetryError.unavailable }
            return try withJob(id, matching: record.stagingIdentity) { directory, _ in
                try Self.lock(directory, nonblocking: true)
                let receipt: Receipt
                do {
                    receipt = try Self.retryReceipt(in: directory, record: record)
                } catch {
                    record.retryReceiptValid = false
                    record.revision += 1
                    try save(record, in: lock)
                    throw error
                }
                record.merge(receipt.result)
                guard record.accepted < record.manifest.captures.count else { throw RetryError.alreadyComplete }

                let wasStopped = record.cooperativeStopRequested
                record.runnerReturned = false
                record.cooperativeStopRequested = nil
                record.retryReceiptDigest = receipt.digest
                record.runnerIssue = nil
                record.runnerIssueFromRetry = nil
                record.message = nil
                record.revision += 1
                try save(record, in: lock)
                do {
                    try Self.removeStop(in: directory)
                } catch {
                    // This attempt could not have launched, so leave its staging available.
                    record.cooperativeStopRequested = wasStopped
                    try restoreRetry(&record, message: error.localizedDescription, in: lock)
                    throw error
                }
                return record
            }
        }
    }

    // ExportPluginRunner calls this off the main actor immediately before invoking the helper.
    nonisolated func validateRetryReceipt(_ id: UUID) throws {
        try withRecordsLock { _ in
            let record = try load(id)
            guard let digest = record.retryReceiptDigest, record.retry != nil,
                  !record.runnerReturned, !record.stoppedBeforeLaunch else { throw RetryError.unavailable }
            try withJob(id, matching: record.stagingIdentity) { directory, _ in
                try Self.lock(directory, nonblocking: true)
                guard try Self.retryReceipt(in: directory, record: record).digest == digest else {
                    throw RetryError.receiptChanged
                }
            }
        }
    }

    func finishRetryBeforeLaunch(_ id: UUID, message: String) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard record.retryReceiptDigest != nil, !record.runnerReturned else { return record }
            try restoreRetry(&record, message: message, in: lock)
            return record
        }
    }

    private func restoreRetry(_ record: inout ExportJobRecord, message: String, in lock: Int32) throws {
        let receipt = try? withJob(record.id, matching: record.stagingIdentity) { directory, _ in
            try Self.retryReceipt(in: directory, record: record)
        }
        record.retryReceiptValid = if let receipt, let digest = record.retryReceiptDigest {
            receipt.digest == digest
        } else {
            false
        }
        record.runnerReturned = true
        record.retryReceiptDigest = nil
        record.runnerIssue = message
        record.message = message
        record.revision += 1
        try save(record, in: lock)
    }

    func finishBeforeLaunch(_ id: UUID, message: String, refused: Bool = false) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard !record.runnerReturned, record.retryReceiptDigest == nil else { throw RetryError.unavailable }
            record.stoppedBeforeLaunch = true
            record.refusedBeforeLaunch = refused ? true : nil
            record.message = message
            record.revision += 1
            try save(record, in: lock)
            try? withJob(id, matching: record.stagingIdentity) { directory, _ in
                Self.removePreparedFiles(record.manifest.captures, from: directory)
            }
            return record
        }
    }

    @discardableResult
    func requestStop(_ id: UUID, interruptingForQuit: Bool = false) throws -> ExportJobRecord {
        try withRecordsLock { lock in
            var record = try load(id)
            guard !record.stoppedBeforeLaunch else { return record }
            try withJob(id, matching: record.stagingIdentity) { directory, _ in
                if interruptingForQuit {
                    if record.interruptedOnQuit != true {
                        record.interruptedOnQuit = true
                        record.revision += 1
                        try save(record, in: lock)
                    }
                    if record.runnerReturned {
                        Self.removePreparedFiles(record.manifest.captures, from: directory)
                        return
                    }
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
                if !interruptingForQuit, !record.runnerReturned, record.cooperativeStopRequested != true {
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
        var state = stat()
        guard fstat(job, &state) == 0 else { throw Self.posixError() }
        let identity = "\(state.st_dev):\(state.st_ino):\(state.st_birthtimespec.tv_sec):\(state.st_birthtimespec.tv_nsec)"
        guard expected == nil || expected == identity else { throw POSIXError(.ESTALE) }
        return try action(job, identity)
    }

    private nonisolated func withRecordsLock<T>(_ action: (Int32) throws -> T) throws -> T {
        let lock = open(records.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Self.posixError() }
        defer { close(lock) }
        try Self.lock(lock)
        return try action(lock)
    }

    private static func lock(_ descriptor: Int32, nonblocking: Bool = false) throws {
        while flock(descriptor, LOCK_EX | (nonblocking ? LOCK_NB : 0)) != 0 {
            if errno == EINTR { continue }
            if nonblocking, errno == EWOULDBLOCK { throw RetryError.alreadyRunning }
            throw posixError()
        }
    }

    private static func removeStop(in directory: Int32) throws {
        var state = stat()
        if fstatat(directory, "stop", &state, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw posixError()
        }
        guard state.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.ESTALE) }
        guard unlinkat(directory, "stop", 0) == 0 else { throw posixError() }
        try synchronize(directory)
    }

    private struct Receipt {
        let result: ExportJobResult
        let data: Data
        var digest: Data { Data(SHA256.hash(data: data)) }
    }

    private static func readReceipt(in directory: Int32, for manifest: ExportJobManifest) throws -> Receipt {
        let data = try readFile(openat(directory, "result.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC),
                                maximum: ExportProtocol.maximumEncodedBytes)
        let result = try JSONDecoder().decode(ExportJobResult.self, from: data)
        try result.validate(against: manifest)
        return Receipt(result: result, data: data)
    }

    private static func retryReceipt(in directory: Int32, record: ExportJobRecord) throws -> Receipt {
        guard let receipt = try? readReceipt(in: directory, for: record.manifest),
              record.receiptPreservesAccepted(receipt.result) else { throw RetryError.receiptChanged }
        return receipt
    }

    private enum RetryError: LocalizedError {
        case unavailable
        case receiptChanged
        case alreadyRunning
        case alreadyComplete

        var errorDescription: String? {
            switch self {
            case .unavailable: "This export can’t retry with the current exporter."
            case .receiptChanged: "The export result changed. Check the result before retrying."
            case .alreadyRunning: "This export is already running."
            case .alreadyComplete: "This export is already complete. Check the result."
            }
        }
    }

    private static func removePreparedFiles(_ captures: [ExportPreparedCapture], from directory: Int32) {
        let files = openat(directory, "files", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard files >= 0 else { return }
        defer { close(files) }
        for capture in captures {
            let name = capture.id.uuidString
            let folder = openat(files, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { continue }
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
        if !record.outcomes.isEmpty {
            let result = ExportJobResult(jobID: id, extensionIdentifier: record.manifest.extensionIdentifier,
                                         captures: record.outcomes)
            try result.validate(against: record.manifest)
        }
        return record
    }

    private nonisolated func recordURL(_ id: UUID) -> URL { records.appending(path: "\(id.uuidString).json") }

    // A record contains the manifest, reconciled outcomes, and (for retryable jobs) staging proofs.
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
