import Foundation
import os

public struct JobProgressCount: Codable, Equatable, Sendable {
    public let completed: Int
    public let total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

public enum JobLogWorkflow: String, Codable, CaseIterable, Identifiable, Sendable {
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

    public var id: Self { self }
}

public enum JobLogSeverity: String, Codable, CaseIterable, Sendable {
    case info = "Info"
    case warning = "Warning"
    case error = "Error"
}

public enum JobLogAttention: String, Codable, Sendable {
    case untilJobCompletes, untilAcknowledged
}

public struct JobLogEvent: Codable, Equatable, Identifiable, Sendable {
    public struct Context: Codable, Equatable, Sendable {
        public var action: String?
        public var failure: FileOperationFailure?
        public var transferID: UUID?
        public var role: FileJobRole?
        public var sourcePath: String?
        public var transfer: TransferResult?
        public var verifiedPaths: [String]?

        public init(action: String? = nil, failure: FileOperationFailure? = nil, transferID: UUID? = nil,
                    role: FileJobRole? = nil, sourcePath: String? = nil, transfer: TransferResult? = nil,
                    verifiedPaths: [String]? = nil) {
            self.action = action
            self.failure = failure
            self.transferID = transferID
            self.role = role
            self.sourcePath = sourcePath
            self.transfer = transfer
            self.verifiedPaths = verifiedPaths
        }
    }

    public struct TransferResult: Codable, Equatable, Sendable {
        public let primary: JobProgressCount
        public let backup: JobProgressCount?
        public let backupPath: String?

        public init(primary: JobProgressCount, backup: JobProgressCount?, backupPath: String?) {
            self.primary = primary
            self.backup = backup
            self.backupPath = backupPath
        }
    }

    public let id: UUID
    public let timestamp: Date
    public let jobID: UUID?
    public let workflow: JobLogWorkflow
    public let severity: JobLogSeverity
    public let step: String
    public let message: String
    public let affectedPath: String?
    public let attention: JobLogAttention?
    public let context: Context?

    public var footerAttention: JobLogAttention? {
        attention ?? (severity == .error ? .untilJobCompletes : nil)
    }

    fileprivate var resolvesJobIssues: Bool { jobID != nil && severity == .info && step == "Done" }

    public init(jobID: UUID?, workflow: JobLogWorkflow, severity: JobLogSeverity = .info,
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

    public var isRoutineFileEvent: Bool {
        guard workflow == .application, severity == .info else { return false }
        return switch step {
        case "Publishing undo", "Publishing redo", "Verified metadata",
             "Verified move source retired", "Original moved to Trash": true
        default: false
        }
    }

    private static func bounded(_ value: String, limit: Int) -> String {
        guard value.utf8.count > limit else { return value }
        return String(decoding: value.utf8.prefix(limit), as: UTF8.self) + "…"
    }
}

public struct JobLogQuery: Equatable, Sendable {
    public enum Order: String, CaseIterable, Identifiable, Sendable {
        case newestFirst = "Newest First"
        case oldestFirst = "Oldest First"

        public var id: Self { self }
    }

    public var jobID: UUID?
    public var workflow: JobLogWorkflow?
    public var errorsOnly = false
    public var search = ""
    public var order = Order.newestFirst
    public var includesFileEvents = true

    public init(jobID: UUID? = nil, workflow: JobLogWorkflow? = nil, errorsOnly: Bool = false, search: String = "",
                order: Order = .newestFirst, includesFileEvents: Bool = true) {
        self.jobID = jobID
        self.workflow = workflow
        self.errorsOnly = errorsOnly
        self.search = search
        self.order = order
        self.includesFileEvents = includesFileEvents
    }

    public func includes(_ event: JobLogEvent, matching text: String) -> Bool {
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

public struct JobLogIssueGroup: Equatable, Identifiable {
    public let event: JobLogEvent
    public var occurrenceIDs: [UUID]
    public var id: UUID { event.id }
}

public struct JobLogFooterSummary: Equatable, Sendable {
    public let occurrences: [JobLogEvent]
    public let storageError: String?

    public init(occurrences: [JobLogEvent], storageError: String?) {
        self.occurrences = occurrences
        self.storageError = storageError
    }

    public var errors: [JobLogEvent] {
        JobLogSnapshot.groupIssues(occurrences.filter { $0.severity == .error }).map(\.event)
    }
}

public struct JobLogSnapshot: Sendable {
    public struct Job: Identifiable, Sendable {
        public let id: UUID
        public let workflow: JobLogWorkflow
        public let date: Date
        public var destination: String?
        public var transferSummary: FileJobSummary?

        public init(id: UUID, workflow: JobLogWorkflow, date: Date, destination: String? = nil,
                    transferSummary: FileJobSummary? = nil) {
            self.id = id
            self.workflow = workflow
            self.date = date
            self.destination = destination
            self.transferSummary = transferSummary
        }
    }

    public let entries: [JobLogEvent]
    /// Includes events excluded by search, workflow, job and file-event filters.
    public let totalEntryCount: Int
    public let jobs: [Job]
    public let storageError: String?
    public var transferResults: [UUID: JobLogEvent.TransferResult] = [:]

    public func currentErrors(since sessionStart: Date) -> [JobLogEvent] {
        Self.currentErrors(in: entries, since: sessionStart)
    }

    public static func currentErrors(in newestFirst: [JobLogEvent], since sessionStart: Date) -> [JobLogEvent] {
        groupIssues(currentIssueOccurrences(in: newestFirst, since: sessionStart).filter { $0.severity == .error })
            .map(\.event)
    }

    public static func currentIssueOccurrences(in newestFirst: [JobLogEvent], since sessionStart: Date) -> [JobLogEvent] {
        var resolved = Set<UUID>()
        return newestFirst.filter { event in
            if event.resolvesJobIssues, let jobID = event.jobID { resolved.insert(jobID) }
            guard event.timestamp >= sessionStart, let attention = event.footerAttention else { return false }
            return attention == .untilAcknowledged || (event.jobID.map { !resolved.contains($0) } ?? true)
        }
    }

    public static func groupIssues(_ occurrences: [JobLogEvent], excluding acknowledged: Set<UUID> = []) -> [JobLogIssueGroup] {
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
public final class JobLog: @unchecked Sendable {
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

    public struct Limits: Sendable {
        public let pending, entries, bytes, coalescingMilliseconds: Int

        public init(pending: Int = 256, entries: Int = 4_096, bytes: Int = 4 * 1_024 * 1_024,
                    coalescingMilliseconds: Int = 80) {
            self.pending = pending
            self.entries = entries
            self.bytes = bytes
            self.coalescingMilliseconds = coalescingMilliseconds
        }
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

    public init(fileURL: URL, limits: Limits = .init()) {
        precondition(limits.pending > 0 && limits.entries > 0 && limits.bytes > 0 && limits.coalescingMilliseconds >= 0)
        self.limits = limits
        file = FileStore(url: fileURL, limits: limits)
    }

    /// Activity owns acknowledgment. Compaction can forget those occurrences
    /// without erasing their entries from the visible diagnostic log.
    public func setAcknowledgedIssues(_ ids: Set<UUID>) {
        queue.async { self.file.acknowledged = ids }
    }

    public func record(_ event: JobLogEvent) {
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

    public func changes() -> AsyncStream<Void> {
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

    public func footerSummaries(since start: Date) -> AsyncStream<JobLogFooterSummary> {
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

    public func footerSummary(since start: Date) async -> JobLogFooterSummary {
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

    public func snapshot(matching query: JobLogQuery = .init()) async -> JobLogSnapshot {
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
                continuation.resume(returning: JobLogSnapshot(entries: entries, totalEntryCount: chronological.count,
                                                               jobs: jobs, storageError: error,
                                                               transferResults: transfers))
            }
        }
    }

    public func openFile() async throws -> URL {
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

    public func save(to destination: URL) async throws {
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
    public func fullReport() async throws -> String {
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

    public func clear() async throws {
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

    /// A complete report can exceed the progress mailbox. Queue it as one
    /// write so an immediate snapshot or quit also waits for the whole report.
    public func recordReport(_ events: [JobLogEvent], completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            self.drain()
            do {
                try self.file.appendReport(events)
                self.writingError = nil
                completion(.success(()))
            } catch {
                self.writingError = error.localizedDescription
                completion(.failure(error))
            }
            for observer in self.observers.values { observer.yield(()) }
        }
    }

    /// Append the terminal event last and wait for the write before retiring the journal.
    public func recordReport(_ events: [JobLogEvent]) async throws {
        guard !events.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            recordReport(events) { continuation.resume(with: $0) }
        }
    }

    /// A worker can retire its temporary recovery evidence only after the result reached the Log.
    public func recorded(_ event: JobLogEvent) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                self.drain()
                continuation.resume(returning: self.writingError == nil && self.file.contains(event.id))
            }
        }
    }

    /// Normal app termination waits for the pending batch. Diagnostic failures cannot block a quit.
    public func flush() async {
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
        var acknowledged: Set<UUID> = []
        // Only unresolved events that have aged out of the bounded log live here.
        private var pending: [JobLogEvent] = []
        private var pendingURL: URL { url.appendingPathExtension("attention") }

        // Ordinary diagnostics reuse the previous footer projection.
        private var footerCache: (start: Date, occurrences: [JobLogEvent])?

        private static func affectsFooter(_ event: JobLogEvent) -> Bool {
            event.footerAttention != nil || event.resolvesJobIssues
        }

        mutating func currentIssueOccurrences(since start: Date) -> [JobLogEvent] {
            if let footerCache, footerCache.start == start { return footerCache.occurrences }
            let occurrences = issues(in: entries, since: start)
            footerCache = (start, occurrences)
            return occurrences
        }

        private func issues(in lines: [Line], since start: Date) -> [JobLogEvent] {
            // Equal timestamps use reverse insertion order, just like the newest-first log.
            let relevant = (pending + lines.map(\.event)).enumerated()
                .filter { $0.element.timestamp >= start && Self.affectsFooter($0.element) }
                .sorted { first, second in
                    if first.element.timestamp == second.element.timestamp { return first.offset > second.offset }
                    return first.element.timestamp > second.element.timestamp
                }
            var seen = Set<UUID>()
            return JobLogSnapshot.currentIssueOccurrences(in: relevant.map(\.element), since: start)
                .filter { seen.insert($0.id).inserted }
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
            let archive = open(pendingURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if archive >= 0 || errno != ENOENT {
                let input = try regularHandle(archive, at: pendingURL)
                defer { try? input.close() }
                pending = try decoder.decode([JobLogEvent].self, from: input.readToEnd() ?? Data())
            }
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

        func contains(_ id: UUID) -> Bool {
            entries.contains { $0.event.id == id } || pending.contains { $0.id == id }
        }

        /// A process may exit after writing only part of a report. Compare
        /// stable occurrence IDs on the same queue that appends the remainder.
        mutating func appendReport(_ events: [JobLogEvent]) throws {
            try loadIfNeeded()
            var seen = Set(entries.map(\.event.id))
            seen.formUnion(pending.map(\.id))
            // Older exports used a random terminal ID. An archived failure
            // also settles the command, but a group's informational “Failed”
            // detail does not. Still fill in any missing group rows.
            if let terminal = events.last, terminal.workflow == .export, terminal.id == terminal.jobID,
               !seen.contains(terminal.id) {
                func settled(_ event: JobLogEvent) -> Bool {
                    event.workflow == .export && event.jobID == terminal.id
                        && ((event.step == "Failed" && event.severity == .error)
                            || event.step == "Stopped" || event.step == "Done")
                }
                if entries.contains(where: { settled($0.event) }) || pending.contains(where: settled) {
                    seen.insert(terminal.id)
                }
            }
            let missing = events.filter { seen.insert($0.id).inserted }
            if !missing.isEmpty { try append(missing) }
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
            let kept = Set(retained.map(\.event.id)).union(acknowledged)
            let unresolved = issues(in: entries + newLines, since: .distantPast)
                .reversed().filter { !kept.contains($0.id) }
            // Save before replacing the log. If interrupted, duplicate IDs are
            // collapsed on read and the full diagnostic log is still intact.
            if pending != unresolved {
                try encoder.encode(unresolved).write(to: pendingURL, options: .atomic)
                pending = unresolved
            }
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
