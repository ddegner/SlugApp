import Darwin
import Foundation
import FrameReviewCore

struct ExportJobRecord: Codable, Identifiable, Sendable {
    let manifest: ExportJobManifest
    let exporterName: String
    let createdAt: Date
    let stagingIdentity: String
    var preparedCopies: ExportPreparedCopiesOwnership? = nil
    var revision = 0
    var outcomes: [ExportCaptureResult] = []
    var shareURL: String?
    var shareURLs: [String]?
    var expectsShareURL: Bool?
    var draftStatus: ExportDraftStatus?
    var galleryURL: String?
    var catalogPath: String?
    var values: [String: String]?
    var batchID: UUID?
    var runnerReturned = false
    var stoppedBeforeLaunch = false
    var refusedBeforeLaunch: Bool? = nil
    var interruptedOnQuit: Bool? = nil
    var cooperativeStopRequested: Bool? = nil
    var runnerIssue: String?
    var message: String?
    // Read older logs without resuming their work or modifying their files.
    var retry: ExportRetryRegistration? = nil

    var id: UUID { manifest.jobID }
    var accepted: Int { outcomes.count { $0.status == .accepted } }
    var failed: Int { outcomes.count { $0.status == .failed } }
    var pending: Int { manifest.captures.count - accepted - failed }
    var logJob: JobLogSnapshot.Job {
        let group = batchID == nil ? nil : deliveryFolder.split(separator: "/").last
        let title = group.map { "\(exporterName) · \($0)" } ?? exporterName
        return .init(id: id, workflow: .export, date: createdAt, destination: title)
    }

    fileprivate var needsLogAttention: Bool {
        !stoppedBeforeLaunch && (!runnerReturned || pending > 0 || failed > 0 || message != nil)
    }

    var deliveryUnknown: Bool {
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
        preparedCopies: ExportPreparedCopiesOwnership? = nil, batchID: UUID? = nil, expectsShareURL: Bool? = nil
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
        let sorted = try recordIDsNewestFirst()
        let recentLimit = 20
        let candidates = includingActionable ? sorted[...] : sorted.prefix(recentLimit)
        return try candidates.enumerated().compactMap { index, id in
            try Task.checkCancellation()
            guard let record = try? load(id), index < recentLimit || record.needsLogAttention else { return nil }
            return entryFor(record)
        }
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

    func record(_ id: UUID) throws -> ExportJobRecord { try load(id) }

    func reconcile(_ id: UUID, runnerReturned: Bool = false, runnerIssue: String? = nil) throws -> ExportJobRecord {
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
                record.message = receipt.validatedOutputIssue ?? (record.pending > 0 ? record.runnerIssue : nil)
                if record.message == nil, (receipt.shareURL != nil && receipt.validatedShareURL == nil) ||
                    (receipt.shareURLs != nil && record.shareURLs == nil) {
                    record.message = "The plugin returned an invalid sharing link."
                } else if record.message == nil, receipt.hasInvalidOutputs {
                    record.message = "The plugin returned an invalid optional result."
                } else if record.message == nil, record.expectsShareURL == true, record.runnerIssue != nil {
                    record.message = "The sharing plugin did not finish normally. Check the destination."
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

    func finishBeforeLaunch(_ id: UUID, message: String, refused: Bool = false) throws -> ExportJobRecord {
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
                    if record.runnerReturned { return }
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
        let identity = try Self.directoryIdentity(job)
        guard expected == nil || expected == identity else { throw POSIXError(.ESTALE) }
        return try action(job, identity)
    }

    /// Reserve the one draft action before starting the external draft service.
    func updateDraft(_ id: UUID, link: String, status: ExportDraftStatus) throws -> ExportJobRecord {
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
