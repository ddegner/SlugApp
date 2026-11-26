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
    var runnerIssue: String?
    var message: String?

    var id: UUID { manifest.jobID }
    var accepted: Int { outcomes.count { $0.status == .accepted } }
    var failed: Int { outcomes.count { $0.status == .failed } }
    var pending: Int { manifest.captures.count - accepted - failed }

    mutating func merge(_ result: ExportJobResult) throws {
        try result.validate(against: manifest)
        var byID = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
        for entry in result.captures where byID[entry.id]?.status != .accepted {
            byID[entry.id] = entry
        }
        outcomes = manifest.captures.compactMap { byID[$0.id] }
    }
}

actor ExportJobStore {
    nonisolated let jobsRoot: URL
    private let records: URL

    init(root: URL) {
        jobsRoot = root.appending(path: "Jobs", directoryHint: .isDirectory)
        records = root.appending(path: "Records", directoryHint: .isDirectory)
    }

    nonisolated func jobDirectory(_ id: UUID) -> URL {
        jobsRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func register(_ manifest: ExportJobManifest, exporterName: String, expectedStagingIdentity: String? = nil) throws -> ExportJobRecord {
        let identity = try withJob(manifest.jobID, matching: expectedStagingIdentity) { _, identity in identity }
        let record = ExportJobRecord(manifest: manifest, exporterName: exporterName, createdAt: Date(), stagingIdentity: identity)
        guard !FileManager.default.fileExists(atPath: recordURL(record.id).path) else { throw CocoaError(.fileWriteFileExists) }
        do { try save(record) }
        catch {
            if let written = try? load(record.id), written.stagingIdentity == identity {
                try? FileManager.default.removeItem(at: recordURL(record.id))
            }
            throw error
        }
        return record
    }

    func recent() throws -> [ExportJobRecord] {
        guard FileManager.default.fileExists(atPath: records.path) else { return [] }
        let dates: Set<URLResourceKey> = [.creationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: Array(dates),
                                                                  options: [.skipsHiddenFiles])
        return entries.compactMap { file -> (UUID, Date)? in
            guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else {
                return nil
            }
            return (id, (try? file.resourceValues(forKeys: dates).creationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.prefix(20).compactMap { try? load($0.0) }
    }

    func reconcile(_ id: UUID, runnerReturned: Bool = false, runnerIssue: String? = nil) throws -> ExportJobRecord {
        var record = try load(id)
        guard !record.stoppedBeforeLaunch else { return record }
        record.runnerReturned = record.runnerReturned || runnerReturned
        if let runnerIssue { record.runnerIssue = runnerIssue }
        do {
            let data = try withJob(id, matching: record.stagingIdentity) { directory, _ in
                try Self.readFile(openat(directory, "result.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC),
                                  maximum: ExportProtocol.maximumEncodedBytes)
            }
            let result = try JSONDecoder().decode(ExportJobResult.self, from: data)
            try record.merge(result)
            record.message = record.pending == 0 ? nil : record.runnerIssue
        } catch let error as POSIXError where error.code == .ENOENT {
            record.message = record.runnerIssue ?? record.message
        } catch {
            record.message = "Could not read the export result. \(error.localizedDescription)"
        }
        record.revision += 1
        try save(record)
        if record.runnerReturned, record.accepted == record.manifest.captures.count {
            try? withJob(id, matching: record.stagingIdentity) { directory, _ in
                Self.removePreparedFiles(record.manifest.captures, from: directory)
            }
        }
        return record
    }

    func finishBeforeLaunch(_ id: UUID, message: String) throws -> ExportJobRecord {
        var record = try load(id)
        record.stoppedBeforeLaunch = true
        record.message = message
        record.revision += 1
        try save(record)
        try? withJob(id, matching: record.stagingIdentity) { directory, _ in
            Self.removePreparedFiles(record.manifest.captures, from: directory)
        }
        return record
    }

    func requestStop(_ id: UUID) throws {
        let record = try load(id)
        try withJob(id, matching: record.stagingIdentity) { directory, _ in
            let marker = openat(directory, "stop", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if marker >= 0 { close(marker); return }
            guard errno == EEXIST else { throw Self.posixError() }
            var state = stat()
            guard fstatat(directory, "stop", &state, AT_SYMLINK_NOFOLLOW) == 0,
                  state.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.ESTALE) }
        }
    }

    private func withJob<T>(_ id: UUID, matching expected: String? = nil, _ action: (Int32, String) throws -> T) throws -> T {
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

    private func load(_ id: UUID) throws -> ExportJobRecord {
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

    private func recordURL(_ id: UUID) -> URL { records.appending(path: "\(id.uuidString).json") }

    private static let recordLimit = ExportProtocol.maximumEncodedBytes * 2 + 1024 * 1024

    private func save(_ record: ExportJobRecord) throws {
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = recordURL(record.id)
        // The initial record becomes durable before an external helper can start.
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= Self.recordLimit else { throw ExportProtocolError.invalidResult("The local export record is too large.") }
        try bytes.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.creationDate: record.createdAt], ofItemAtPath: file.path)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
        let directory = open(records.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw Self.posixError() }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw Self.posixError() }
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

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
