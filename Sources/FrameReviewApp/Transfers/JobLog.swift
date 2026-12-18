import Foundation
import FrameReviewCore
import os

enum JobLogWorkflow: String, Codable, CaseIterable, Identifiable, Sendable {
    case ingest = "Ingest"
    case autoIngest = "Auto Ingest"
    case copyPhotos = "Copy Photos"
    case rename = "Rename"
    case export = "Export"
    case printPhotos = "Print"
    case captureOneCatalog = "Capture One Catalog"
    case saveMetadata = "Save Metadata"
    case batchMetadata = "Batch Metadata"
    case embedMetadata = "Embed Metadata"
    case application = "Application"

    var id: Self { self }
}

enum JobLogSeverity: String, Codable, CaseIterable, Sendable {
    case info = "Info"
    case warning = "Warning"
    case error = "Error"
}

enum JobLogAttention: String, Codable, Sendable {
    case untilJobCompletes, untilAcknowledged
}

struct JobLogEvent: Codable, Equatable, Identifiable, Sendable {
    struct Context: Codable, Equatable, Sendable {
        var action: String?
        var failure: FileOperationFailure?
        var transferID: UUID?
        var role: FileJobRole?
        var sourcePath: String?
        var transfer: TransferResult?
        var verifiedPaths: [String]?
    }

    struct TransferResult: Codable, Equatable, Sendable {
        let primary: JobStatus.Count
        let backup: JobStatus.Count?
        let backupPath: String?
    }

    let id: UUID
    let timestamp: Date
    let jobID: UUID?
    let workflow: JobLogWorkflow
    let severity: JobLogSeverity
    let step: String
    let message: String
    let affectedPath: String?
    let attention: JobLogAttention?
    let context: Context?

    var footerAttention: JobLogAttention? {
        attention ?? (severity == .error ? .untilJobCompletes : nil)
    }

    fileprivate var resolvesJobIssues: Bool { jobID != nil && severity == .info && step == "Done" }

    init(jobID: UUID?, workflow: JobLogWorkflow, severity: JobLogSeverity = .info,
         step: String, message: String, affectedPath: String? = nil,
         timestamp: Date = .now, id: UUID = UUID(), attention: JobLogAttention? = nil, context: Context? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.jobID = jobID
        self.workflow = workflow
        self.severity = severity
        self.step = Self.bounded(step, limit: 256)
        self.message = Self.bounded(message, limit: 4_096)
        self.affectedPath = affectedPath.map { Self.bounded($0, limit: 4_096) }
        self.attention = attention
        self.context = context
    }

    var isRoutineFileEvent: Bool {
        guard workflow == .application, severity == .info else { return false }
        return switch step {
        case "Publishing undo", "Publishing redo", "Verified metadata", "Verified move source retired": true
        default: false
        }
    }

    private static func bounded(_ value: String, limit: Int) -> String {
        guard value.utf8.count > limit else { return value }
        return String(decoding: value.utf8.prefix(limit), as: UTF8.self) + "…"
    }
}

struct JobLogQuery: Equatable, Sendable {
    enum Order: String, CaseIterable, Identifiable, Sendable {
        case newestFirst = "Newest First"
        case oldestFirst = "Oldest First"

        var id: Self { self }
    }

    var jobID: UUID?
    var workflow: JobLogWorkflow?
    var errorsOnly = false
    var search = ""
    var order = Order.newestFirst
    var includesFileEvents = true

    func includes(_ event: JobLogEvent, matching text: String) -> Bool {
        if let jobID, event.jobID != jobID { return false }
        if let workflow, event.workflow != workflow { return false }
        if errorsOnly, event.severity != .error { return false }
        if text.isEmpty { return includesFileEvents || !event.isRoutineFileEvent }
        return [event.message, event.step, event.workflow.rawValue, event.severity.rawValue,
                event.affectedPath, event.jobID?.uuidString, event.context?.action,
                event.context?.sourcePath, event.context?.transferID?.uuidString, event.context?.failure?.code]
            .contains { $0?.localizedStandardContains(text) == true }
            || (event.context?.verifiedPaths?.contains { $0.localizedStandardContains(text) } ?? false)
    }
}

struct JobLogIssueGroup: Equatable, Identifiable {
    let event: JobLogEvent
    var occurrenceIDs: [UUID]
    var id: UUID { event.id }
}

struct JobLogFooterSummary: Equatable, Sendable {
    let occurrences: [JobLogEvent]
    let storageError: String?

    var errors: [JobLogEvent] {
        JobLogSnapshot.groupIssues(occurrences.filter { $0.severity == .error }).map(\.event)
    }
}

struct JobLogSnapshot: Sendable {
    struct Job: Identifiable, Sendable {
        let id: UUID
        let workflow: JobLogWorkflow
        let date: Date
        var destination: String?
        var transferSummary: FileJobSummary?
    }

    let entries: [JobLogEvent]
    let jobs: [Job]
    let storageError: String?
    var transferResults: [UUID: JobLogEvent.TransferResult] = [:]

    func currentErrors(since sessionStart: Date) -> [JobLogEvent] {
        Self.currentErrors(in: entries, since: sessionStart)
    }

    static func currentErrors(in newestFirst: [JobLogEvent], since sessionStart: Date) -> [JobLogEvent] {
        groupIssues(currentIssueOccurrences(in: newestFirst, since: sessionStart).filter { $0.severity == .error })
            .map(\.event)
    }

    static func currentIssueOccurrences(in newestFirst: [JobLogEvent], since sessionStart: Date) -> [JobLogEvent] {
        var resolved = Set<UUID>()
        return newestFirst.filter { event in
            if event.resolvesJobIssues, let jobID = event.jobID { resolved.insert(jobID) }
            guard event.timestamp >= sessionStart, let attention = event.footerAttention else { return false }
            return attention == .untilAcknowledged || (event.jobID.map { !resolved.contains($0) } ?? true)
        }
    }

    static func groupIssues(_ occurrences: [JobLogEvent], excluding acknowledged: Set<UUID> = []) -> [JobLogIssueGroup] {
        struct Key: Hashable {
            let workflow: JobLogWorkflow
            let severity: JobLogSeverity
            let path: String?
            let step: String
            let message: String
        }
        var groups: [JobLogIssueGroup] = []
        var indexByIssue: [Key: Int] = [:]
        var indexByJob: [UUID: Int] = [:]
        for event in occurrences where !acknowledged.contains(event.id) {
            let key = Key(workflow: event.workflow, severity: event.severity, path: event.affectedPath,
                          step: event.step, message: event.message)
            if let index = event.jobID.flatMap({ indexByJob[$0] }) ?? (event.jobID == nil ? indexByIssue[key] : nil) {
                groups[index].occurrenceIDs.append(event.id)
            } else {
                if let id = event.jobID { indexByJob[id] = groups.count }
                else { indexByIssue[key] = groups.count }
                groups.append(JobLogIssueGroup(event: event, occurrenceIDs: [event.id]))
            }
        }
        return groups
    }
}

/// Log data is diagnostic. The transfer journal and export receipts remain responsible for recovery.
/// Only the mailbox crosses queues. File IO, snapshots and subscriptions are confined to `queue`.
final class JobLog: @unchecked Sendable {
    private struct ReportHeader: Encodable {
        let type = "Frame Review Job Log"
        let formatVersion = 1
        let appVersion: String?
        let appBuild: String?
        let macOS: String
        let copiedAt: String
        let retainedEntries: Int
        let storageError: String?
    }

    struct Limits: Sendable {
        var pending = 256
        var entries = 4_096
        var bytes = 4 * 1_024 * 1_024
        var coalescingMilliseconds = 80
    }

    private struct Mailbox {
        var events: [JobLogEvent] = []
        var dropped = 0
        var drainScheduled = false
    }

    private let queue = DispatchQueue(label: "com.degner.framereview.job-log", qos: .utility)
    private let mailbox = OSAllocatedUnfairLock(initialState: Mailbox())
    private let limits: Limits
    private var file: FileStore
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var writingError: String?

    init(fileURL: URL, limits: Limits = .init()) {
        precondition(limits.pending > 0 && limits.entries > 0 && limits.bytes > 0 && limits.coalescingMilliseconds >= 0)
        self.limits = limits
        file = FileStore(url: fileURL, limits: limits)
    }

    func record(_ event: JobLogEvent) {
        let schedule = mailbox.withLock { pending in
            if pending.events.count == limits.pending {
                pending.dropped += 1
                if let info = pending.events.firstIndex(where: { $0.severity == .info }) {
                    pending.events.remove(at: info)
                } else if event.severity == .info {
                    return false
                } else if let warning = pending.events.firstIndex(where: { $0.severity == .warning }) {
                    pending.events.remove(at: warning)
                } else if event.severity == .error {
                    pending.events.removeFirst()
                } else {
                    return false
                }
            }
            pending.events.append(event)
            guard !pending.drainScheduled else { return false }
            pending.drainScheduled = true
            return true
        }
        if schedule {
            queue.asyncAfter(deadline: .now() + .milliseconds(limits.coalescingMilliseconds)) { self.drain() }
        }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            queue.async {
                self.observers[id] = continuation
                continuation.yield(())
            }
            continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        }
    }

    private func removeObserver(_ id: UUID) {
        queue.async { [weak self] in self?.observers[id] = nil }
    }

    func footerSummaries(since start: Date) -> AsyncStream<JobLogFooterSummary> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task.detached(priority: .utility) { [self] in
                var previous: JobLogFooterSummary?
                for await _ in changes() {
                    let summary = await footerSummary(since: start)
                    guard !Task.isCancelled else { break }
                    if previous != summary {
                        previous = summary
                        continuation.yield(summary)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func footerSummary(since start: Date) async -> JobLogFooterSummary {
        await withCheckedContinuation { continuation in
            queue.async {
                var error = self.writingError
                do { try self.file.loadIfNeeded() }
                catch let failure { error = failure.localizedDescription }
                continuation.resume(returning: JobLogFooterSummary(
                    occurrences: self.file.currentIssueOccurrences(since: start), storageError: error
                ))
            }
        }
    }

    func snapshot(matching query: JobLogQuery = .init()) async -> JobLogSnapshot {
        await withCheckedContinuation { continuation in
            queue.async {
                // An explicit read must see a completion recorded since the last batch.
                self.drain()
                var error = self.writingError
                do { try self.file.loadIfNeeded() }
                catch let failure { error = failure.localizedDescription }
                let chronological = self.file.entries.enumerated().sorted { first, second in
                    let firstTime = first.element.event.timestamp, secondTime = second.element.event.timestamp
                    return firstTime == secondTime ? first.offset < second.offset : firstTime < secondTime
                }
                var seen: Set<UUID> = []
                var transfers: [UUID: JobLogEvent.TransferResult] = [:]
                let jobs: [JobLogSnapshot.Job] = chronological.reversed().compactMap { line in
                    let event = line.element.event
                    guard let id = event.jobID else { return nil }
                    if let result = event.context?.transfer, transfers[id] == nil { transfers[id] = result }
                    guard seen.insert(id).inserted else { return nil }
                    return .init(id: id, workflow: event.workflow, date: event.timestamp)
                }
                let text = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = chronological.lazy.map(\.element.event).filter { query.includes($0, matching: text) }
                let entries = query.order == .newestFirst ? Array(matches.reversed()) : Array(matches)
                continuation.resume(returning: JobLogSnapshot(entries: entries, jobs: jobs, storageError: error,
                                                               transferResults: transfers))
            }
        }
    }

    func openFile() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.drain()
                    try self.file.ensureExists()
                    continuation.resume(returning: self.file.url)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func save(to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.drain()
                    try self.file.export(to: destination)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// The clipboard report uses the whole retained log, including entries hidden by the window's filters.
    func fullReport() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.drain()
                var storageError = self.writingError
                do { try self.file.loadIfNeeded() }
                catch { storageError = error.localizedDescription }
                let header = ReportHeader(
                    appVersion: AppMetadata.version,
                    appBuild: AppMetadata.build,
                    macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                    copiedAt: Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt).format(.now),
                    retainedEntries: self.file.entries.count, storageError: storageError
                )
                do { continuation.resume(returning: try self.file.report(header)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func clear() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.drain()
                    try self.file.clear()
                    self.writingError = nil
                    for observer in self.observers.values { observer.yield(()) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Normal app termination waits for the pending batch. Diagnostic failures cannot block a quit.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.drain()
                continuation.resume()
            }
        }
    }

    private func drain() {
        var batch = mailbox.withLock { pending -> Mailbox in
            let batch = pending
            pending = Mailbox()
            return batch
        }
        guard !batch.events.isEmpty else { return }
        let unsavedCount = batch.events.count + batch.dropped
        if batch.dropped > 0 {
            batch.events.append(JobLogEvent(jobID: nil, workflow: .application, severity: .warning,
                                            step: "Log buffer", message: "\(batch.dropped) events could not be logged."))
        }
        do {
            try file.append(batch.events)
            writingError = nil
        } catch {
            writingError = error.localizedDescription
            mailbox.withLock { $0.dropped += unsavedCount }
        }
        for observer in observers.values { observer.yield(()) }
    }

    private struct FileStore {
        struct Line {
            let event: JobLogEvent
            let bytes: Data
        }

        let url: URL
        let limits: Limits
        private let encoder: JSONEncoder
        private let decoder: JSONDecoder
        private(set) var entries: [Line] = []
        private var diskBytes = 0
        private var needsRewrite = false
        private var loaded = false

        // Ordinary diagnostics reuse the previous footer projection.
        private var footerCache: (start: Date, occurrences: [JobLogEvent])?

        private static func affectsFooter(_ event: JobLogEvent) -> Bool {
            event.footerAttention != nil || event.resolvesJobIssues
        }

        mutating func currentIssueOccurrences(since start: Date) -> [JobLogEvent] {
            if let footerCache, footerCache.start == start { return footerCache.occurrences }
            // Equal timestamps use reverse insertion order, just like the newest-first log.
            let relevant = entries.lazy.map(\.event).enumerated()
                .filter { $0.element.timestamp >= start && Self.affectsFooter($0.element) }
                .sorted { first, second in
                    if first.element.timestamp == second.element.timestamp { return first.offset > second.offset }
                    return first.element.timestamp > second.element.timestamp
                }
            let occurrences = JobLogSnapshot.currentIssueOccurrences(in: relevant.map(\.element), since: start)
            footerCache = (start, occurrences)
            return occurrences
        }

        init(url: URL, limits: Limits) {
            self.url = url
            self.limits = limits
            let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
            encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .custom { date, destination in
                var value = destination.singleValueContainer()
                try value.encode(iso.format(date))
            }
            decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { source in
                try iso.parse(source.singleValueContainer().decode(String.self))
            }
        }

        mutating func loadIfNeeded() throws {
            guard !loaded else { return }
            footerCache = nil
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if descriptor < 0, errno == ENOENT {
                loaded = true
                entries = []
                diskBytes = 0
                needsRewrite = false
                return
            }
            let input = try regularHandle(descriptor, at: url)
            defer { try? input.close() }
            let size = try input.seekToEnd()
            let start = size > UInt64(limits.bytes) ? size - UInt64(limits.bytes) : 0
            try input.seek(toOffset: start)
            let data = try input.read(upToCount: limits.bytes) ?? Data()
            let lastComplete = data.lastIndex(of: 0x0a)
            let complete = lastComplete.map { data[..<$0] } ?? Data()
            let lines = complete.split(separator: 0x0a)
            let valid = lines.compactMap { line -> Line? in
                guard let event = try? decoder.decode(JobLogEvent.self, from: Data(line)) else { return nil }
                var bytes = Data(line)
                bytes.append(0x0a)
                return Line(event: event, bytes: bytes)
            }
            entries = Array(valid.suffix(limits.entries))
            needsRewrite = start > 0 || entries.count != lines.count || (data.last.map { $0 != 0x0a } ?? false)
            diskBytes = Int(clamping: size)
            loaded = true
        }

        mutating func append(_ events: [JobLogEvent]) throws {
            try loadIfNeeded()
            let newLines = try events.map { event in
                var bytes = try encoder.encode(event)
                bytes.append(0x0a)
                return Line(event: event, bytes: bytes)
            }
            let count = newLines.reduce(0) { $0 + $1.bytes.count }
            do {
                if needsRewrite || diskBytes > limits.bytes - count || entries.count + newLines.count > limits.entries {
                    try compact(with: newLines)
                } else {
                    try ensureParent()
                    let output = try regularHandle(open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600), at: url)
                    defer { try? output.close() }
                    guard try output.seekToEnd() == UInt64(diskBytes) else { throw errorAt(url, code: ESTALE) }
                    try output.write(contentsOf: bytes(of: newLines))
                    diskBytes += count
                    entries.append(contentsOf: newLines)
                    if events.contains(where: Self.affectsFooter) { footerCache = nil }
                }
            } catch {
                // A partial append or an outside file replacement must be reread before a later write.
                loaded = false
                throw error
            }
        }

        mutating func export(to destination: URL) throws {
            try loadIfNeeded()
            guard destination.standardizedFileURL != url.standardizedFileURL else { return }
            try bytes(of: entries).write(to: destination, options: .atomic)
        }

        func report(_ header: ReportHeader) throws -> String {
            var report = try encoder.encode(header)
            report.append(0x0a)
            for line in entries { report.append(line.bytes) }
            return String(decoding: report, as: UTF8.self)
        }

        mutating func clear() throws {
            try loadIfNeeded()
            let previous = entries
            entries = []
            do { try compact(with: []) }
            catch {
                entries = previous
                throw error
            }
        }

        func ensureExists() throws {
            try ensureParent()
            let output = try regularHandle(open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600), at: url)
            try output.close()
        }

        private mutating func compact(with newLines: [Line]) throws {
            let targetCount = max(newLines.count, limits.entries * 3 / 4)
            let targetBytes = max(newLines.reduce(0) { $0 + $1.bytes.count }, limits.bytes * 3 / 4)
            var newest: [Line] = []
            var used = 0
            for line in (entries + newLines).reversed() {
                guard newest.count < min(limits.entries, targetCount) else { break }
                guard line.bytes.count <= min(limits.bytes, targetBytes) - used else { break }
                newest.append(line)
                used += line.bytes.count
            }
            let retained = Array(newest.reversed())
            try ensureParent()
            let temporary = url.deletingLastPathComponent().appending(path: ".job-log-\(UUID()).partial")
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            let output = try regularHandle(descriptor, at: temporary)
            defer {
                try? output.close()
                try? FileManager.default.removeItem(at: temporary)
            }
            try output.write(contentsOf: bytes(of: retained))
            try output.close()
            guard rename(temporary.path, url.path) == 0 else { throw errorAt(url, code: errno) }
            entries = retained
            footerCache = nil
            diskBytes = used
            needsRewrite = false
        }

        private func regularHandle(_ descriptor: Int32, at file: URL) throws -> FileHandle {
            guard descriptor >= 0 else { throw errorAt(file, code: errno) }
            var state = stat()
            guard fstat(descriptor, &state) == 0 else {
                let code = errno
                close(descriptor)
                throw errorAt(file, code: code)
            }
            guard state.st_mode & S_IFMT == S_IFREG else {
                close(descriptor)
                throw errorAt(file, code: EINVAL)
            }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }

        private func ensureParent() throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        private func bytes(of lines: [Line]) -> Data {
            var result = Data(capacity: lines.reduce(0) { $0 + $1.bytes.count })
            for line in lines { result.append(line.bytes) }
            return result
        }

        private func errorAt(_ file: URL, code: Int32) -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: file.path])
        }
    }
}

extension FileOperationFailure.Stage {
    var logTitle: String {
        switch self {
        case .plan: "Check plan"
        case .openDestination: "Open destination"
        case .readSource: "Read source"
        case .writeCopy: "Write copy"
        case .verifyCopy: "Verify copy"
        case .publishCopy: "Publish copy"
        case .rename: "Rename files"
        case .verifyMove: "Verify originals before move"
        case .retireSource: "Move originals to Trash"
        case .writeMetadata: "Write metadata"
        case .journal: "Save transfer record"
        }
    }
}
