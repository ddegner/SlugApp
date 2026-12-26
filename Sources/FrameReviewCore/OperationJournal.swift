import Darwin
import Foundation
import SQLite3

struct IngestJournalSourceRecord {
    let jobID: UUID
    let group: Int
    let receipt: IngestSourceCaptureReceipt
    let route: IngestSourceRoute?
    let itemIDs: [UUID]
}

private struct IngestJournalSourcePayload: Codable {
    let receipt: IngestSourceCaptureReceipt
    let route: IngestSourceRoute?
    let itemIDs: [UUID]
}

struct LegacyIngestSourceGroup {
    let jobID: UUID
    let group: Int
    var items: [FileJobItem]
}

final class OperationJournal {
    let connection: OpaquePointer
    let leaseURL: URL
    private let isReadOnly: Bool
    private var hasSummaryProjection = false
    private var hasIngestSourceProjection = false

    init(url: URL, readOnly: Bool = false) throws {
        if !readOnly {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var pointer: OpaquePointer?
        // Match the writer's descriptor access to avoid intermittent macOS SQLite lock failures.
        // SQLite falls back to a read-only descriptor if the existing file is write-protected.
        let access = SQLITE_OPEN_READWRITE | (readOnly ? 0 : SQLITE_OPEN_CREATE)
        let flags = access | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw FileOperationError.journal("Could not open the database.")
        }
        connection = pointer
        leaseURL = url.appendingPathExtension("lock")
        isReadOnly = readOnly
        do {
            // Keep filtering inside SQLite without decoding every historical file.
            try check(sqlite3_create_function_v2(connection, "slug_is_ingest", 6, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                nil, { context, _, columns in
                    guard let columns else { return }
                    let purpose = FileJobPurpose(
                        kind: sqlite3_value_int(columns[0]) != 0 ? .copy : .rename,
                        photoCopy: sqlite3_value_int(columns[1]) != 0, copyFinish: sqlite3_value_type(columns[2]) != SQLITE_NULL,
                        manualIngest: sqlite3_value_int(columns[3]) != 0, ingestFinish: sqlite3_value_type(columns[4]) != SQLITE_NULL,
                        automatic: sqlite3_value_type(columns[5]) != SQLITE_NULL
                    )
                    sqlite3_result_int(context, purpose.isIngest ? 1 : 0)
                }, nil, nil, nil))
            if readOnly {
                try execute("PRAGMA query_only = ON")
                try configureCancellableReads()
                return
            }
            try execute("PRAGMA busy_timeout = 5000")
            try execute("PRAGMA journal_mode = DELETE")
            try execute("PRAGMA synchronous = FULL")
            try execute("PRAGMA fullfsync = ON")
            try execute("PRAGMA foreign_keys = ON")
            try execute("""
                CREATE TABLE IF NOT EXISTS folder_operations (
                    job_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL,
                    payload BLOB NOT NULL,
                    UNIQUE (job_id, ordinal)
                );
                CREATE TABLE IF NOT EXISTS file_jobs (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    created REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS file_job_items (
                    id TEXT PRIMARY KEY,
                    job_id TEXT NOT NULL REFERENCES file_jobs(id),
                    ordinal INTEGER NOT NULL,
                    payload BLOB NOT NULL,
                    UNIQUE (job_id, ordinal)
                );
                """)
        } catch {
            sqlite3_close(pointer)
            throw error
        }
    }

    deinit { sqlite3_close(connection) }

    private func configureCancellableReads() throws {
        // SQLite calls both handlers synchronously on the task performing this read.
        try check(sqlite3_busy_handler(connection, { _, attempts in
            guard !Task.isCancelled, attempts < 500 else { return 0 }
            if attempts == 0 { FileTransferHistoryReader.onJournalWait?() }
            sqlite3_sleep(10)
            return Task.isCancelled ? 0 : 1
        }, nil))
        sqlite3_progress_handler(connection, 1_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    func acquireExecutionLease() throws -> JournalExecutionLease {
        try JournalExecutionLease(url: leaseURL)
    }

    // Keep a receipt per folder until Activity has recorded the whole command.
    // Updating one member never rewrites the trees of earlier copies.
    func beginFolderJob(_ job: FolderJob) throws {
        try transaction {
            for (index, item) in job.items.enumerated() {
                try writeFolderItem(item, job: job.id, at: index, inserting: true)
            }
        }
    }

    func writeFolderItem(_ item: FolderJob.Item, job: UUID, at index: Int, inserting: Bool = false) throws {
        let sql = inserting ? "INSERT INTO folder_operations(payload, job_id, ordinal) VALUES (?, ?, ?)"
                            : "UPDATE folder_operations SET payload = ? WHERE job_id = ? AND ordinal = ?"
        try statement(sql) { stmt in
            try bind(JSONEncoder().encode(item), to: stmt, at: 1)
            try bind(job.uuidString, to: stmt, at: 2)
            try check(sqlite3_bind_int64(stmt, 3, Int64(index)))
            try done(stmt)
            guard sqlite3_changes(connection) == 1 else { throw FileOperationError.journal("Missing folder operation.") }
        }
    }

    func pendingFolderJobs() throws -> [FolderJob] {
        try statement("SELECT job_id, ordinal, payload FROM folder_operations ORDER BY rowid") { stmt in
            var jobs: [FolderJob] = []
            while try next(stmt) {
                try Task.checkCancellation()
                guard let text = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: text)),
                      let bytes = sqlite3_column_blob(stmt, 2) else { throw FileOperationError.invalidRecipe }
                if jobs.last?.id != id { jobs.append(FolderJob(id: id, items: [])) }
                guard sqlite3_column_int64(stmt, 1) == jobs[jobs.count - 1].items.count else {
                    throw FileOperationError.journal("Incomplete folder operation.")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
                jobs[jobs.count - 1].items.append(try JSONDecoder().decode(FolderJob.Item.self, from: data))
            }
            return jobs
        }
    }

    func finishFolderJob(_ id: UUID) throws {
        try statement("DELETE FROM folder_operations WHERE job_id = ?") { stmt in
            try bind(id.uuidString, to: stmt, at: 1)
            try done(stmt)
        }
    }

    func list() throws -> [FileJob] {
        let marker = try manualIngestColumn()
        return try list("SELECT id, kind, created, \(marker) FROM file_jobs ORDER BY created DESC, rowid")
    }

    private static let ingestPredicate = """
        slug_is_ingest(j.kind = 'copy', s.manual_photo_copy, s.copy_finish_action,
                       s.manual_ingest, s.ingest_finish_action, s.auto_ingest_rule_id)
        """

    func ingestJobs() throws -> [FileJob] {
        // Old journals can lack the summary projection. Keep their original classification.
        guard try summaryProjectionExists() else { return try list().filter(\.isIngest) }
        return try list("""
            SELECT j.id, j.kind, j.created, s.manual_ingest FROM file_job_summaries AS s JOIN file_jobs AS j ON j.id = s.job_id
            WHERE \(Self.ingestPredicate)
            ORDER BY j.created DESC, j.rowid
            """)
    }

    /// Only confirmed Ingest writes this optional first-member field. Read
    /// matching output receipts without decoding a photographer's entire history.
    func ingestContextItems(for urls: Set<URL>) throws -> [(FileJobItem, ExportIngestContext)] {
        let encoded = try JSONEncoder().encode(urls)
        return try statement("""
            SELECT i.payload, json_extract(CAST(first.payload AS TEXT), '$.ingestContext')
            FROM file_job_items AS first
            JOIN file_job_items AS i ON i.job_id = first.job_id
            WHERE first.ordinal = 0 AND json_extract(CAST(first.payload AS TEXT), '$.ingestContext') IS NOT NULL
              AND json_extract(CAST(i.payload AS TEXT), '$.destination') IN (SELECT value FROM json_each(?))
            """) { stmt in
            try bind(String(decoding: encoded, as: UTF8.self), to: stmt, at: 1)
            let decoder = JSONDecoder()
            var matches: [(FileJobItem, ExportIngestContext)] = []
            while try next(stmt) {
                try Task.checkCancellation()
                func data(_ column: Int32) throws -> Data {
                    guard let bytes = sqlite3_column_blob(stmt, column) else {
                        throw FileOperationError.journal("Invalid Ingest output receipt.")
                    }
                    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
                }
                matches.append((try decoder.decode(FileJobItem.self, from: data(0)),
                                try decoder.decode(ExportIngestContext.self, from: data(1))))
            }
            return matches
        }
    }

    private static let summaryColumns = """
        j.id, j.kind, j.created, s.total_count, s.completed_count, s.failed_count,
        s.primary_destination, s.backup_destination, s.manual_photo_copy, s.copy_finish_action,
        s.ingest_finish_action, s.auto_ingest_rule_id, s.manual_ingest
        """

    /// Select the latest accepted Ingest first. Even a completed successor retires
    /// Continue, while a Copy, Rename or an unconfirmed preview leaves it alone.
    func stoppedIngestSummary() throws -> FileJobSummary? {
        try ensureSummaryProjection()
        return try statement("""
            SELECT \(Self.summaryColumns),
                   json_extract(CAST(i.payload AS TEXT), '$.ingestEnding')
            FROM file_jobs j JOIN file_job_summaries s ON s.job_id = j.id
              JOIN file_job_items i ON i.job_id = j.id AND i.ordinal = 0
            WHERE \(Self.ingestPredicate)
              AND COALESCE(json_extract(CAST(i.payload AS TEXT), '$.reviewHistoryReplay'), 0) = 0
            ORDER BY j.rowid DESC LIMIT 1
            """) { stmt in
            guard try next(stmt) else { return nil }
            let latest = try summary(stmt)
            let ending = try optionalColumn(stmt, 13, IngestEnding.init(rawValue:))
            return latest.canContinueIngest(ending: ending) ? latest : nil
        }
    }

    func restoreIngestReceipts(_ job: inout FileJob) throws {
        guard try ingestSourceProjectionExists() else { return }
        try statement("SELECT capture_group, payload FROM file_ingest_source_receipts WHERE job_id = ?") { stmt in
            try bind(job.id.uuidString, to: stmt, at: 1)
            let decoder = JSONDecoder()
            while try next(stmt) {
                try Task.checkCancellation()
                guard let bytes = sqlite3_column_blob(stmt, 1) else { throw FileOperationError.invalidRecipe }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
                let record = try decoder.decode(IngestJournalSourcePayload.self, from: data)
                job.ingestSourceReceipts[Int(sqlite3_column_int64(stmt, 0))] = record.receipt
                job.ingestSourceRoute = record.route
            }
        }
    }

    func ingestSourceRecords(for keys: [String]) throws -> [String: [IngestJournalSourceRecord]] {
        guard !keys.isEmpty, try ingestSourceProjectionExists() else { return [:] }
        let encodedKeys = try JSONEncoder().encode(Array(Set(keys)))
        let decoder = JSONDecoder()
        return try statement("""
            SELECT r.source_key, r.job_id, r.capture_group, r.payload
            FROM json_each(?) AS wanted JOIN file_ingest_source_receipts AS r ON r.source_key = wanted.value
            JOIN file_jobs AS j ON j.id = r.job_id
            ORDER BY j.created DESC, j.rowid
            """) { stmt in
            try bind(String(decoding: encodedKeys, as: UTF8.self), to: stmt, at: 1)
            var records: [String: [IngestJournalSourceRecord]] = [:]
            while try next(stmt) {
                try Task.checkCancellation()
                guard let rawKey = sqlite3_column_text(stmt, 0),
                      let rawID = sqlite3_column_text(stmt, 1), let id = UUID(uuidString: String(cString: rawID)),
                      let bytes = sqlite3_column_blob(stmt, 3) else {
                    throw FileOperationError.journal("Invalid Ingest source receipt.")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 3)))
                let payload = try decoder.decode(IngestJournalSourcePayload.self, from: data)
                records[String(cString: rawKey), default: []].append(IngestJournalSourceRecord(
                    jobID: id, group: Int(sqlite3_column_int64(stmt, 2)), receipt: payload.receipt, route: payload.route,
                    itemIDs: payload.itemIDs
                ))
            }
            return records
        }
    }

    func ingestSourceOutputs(for ids: Set<UUID>) throws -> [UUID: FileJobItem] {
        guard !ids.isEmpty else { return [:] }
        let encodedIDs = try JSONEncoder().encode(ids.map(\.uuidString))
        let decoder = JSONDecoder()
        return try statement("""
            SELECT i.payload FROM json_each(?) AS wanted JOIN file_job_items AS i ON i.id = wanted.value
            """) { stmt in
            try bind(String(decoding: encodedIDs, as: UTF8.self), to: stmt, at: 1)
            var outputs: [UUID: FileJobItem] = [:]
            while try next(stmt) {
                try Task.checkCancellation()
                guard let bytes = sqlite3_column_blob(stmt, 0) else {
                    throw FileOperationError.journal("Invalid Ingest job item.")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                let item = try decoder.decode(FileJobItem.self, from: data)
                outputs[item.id] = item
            }
            return outputs
        }
    }

    func legacyIngestSourceGroups(matching paths: Set<String>) throws -> [String: [LegacyIngestSourceGroup]] {
        guard !paths.isEmpty else { return [:] }
        let projection = try summaryProjectionExists() ? "file_job_summaries" : "(\(Self.summaryBackfillSQL))"
        let excludesTracked = try ingestSourceProjectionExists() ? """
            AND NOT EXISTS (
                SELECT 1 FROM file_ingest_source_receipts AS r
                WHERE r.job_id = i.job_id AND r.capture_group = json_extract(CAST(i.payload AS TEXT), '$.group')
            )
            """ : ""
        let encodedPaths = try JSONEncoder().encode(Array(paths))
        let decoder = JSONDecoder()
        let groups: [LegacyIngestSourceGroup] = try statement("""
            WITH wanted_groups AS MATERIALIZED (
                SELECT DISTINCT i.job_id, json_extract(CAST(i.payload AS TEXT), '$.group') AS capture_group
                FROM \(projection) AS s JOIN file_jobs AS j ON j.id = s.job_id
                JOIN file_job_items AS i ON i.job_id = j.id
                WHERE \(Self.ingestPredicate)
                  AND json_extract(CAST(i.payload AS TEXT), '$.source') IN (SELECT value FROM json_each(?))
                  \(excludesTracked)
            )
            SELECT w.job_id, w.capture_group, i.payload FROM wanted_groups AS w
            JOIN file_jobs AS j ON j.id = w.job_id
            JOIN file_job_items AS i ON i.job_id = w.job_id
                AND json_extract(CAST(i.payload AS TEXT), '$.group') = w.capture_group
            ORDER BY j.created DESC, j.rowid, w.capture_group, i.ordinal
            """) { stmt in
            try bind(String(decoding: encodedPaths, as: UTF8.self), to: stmt, at: 1)
            var groups: [LegacyIngestSourceGroup] = []
            while try next(stmt) {
                try Task.checkCancellation()
                guard let rawID = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: rawID)),
                      let bytes = sqlite3_column_blob(stmt, 2) else {
                    throw FileOperationError.journal("Invalid Ingest job item.")
                }
                let group = Int(sqlite3_column_int64(stmt, 1))
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
                let item = try decoder.decode(FileJobItem.self, from: data)
                if groups.last?.jobID == id, groups.last?.group == group {
                    groups[groups.count - 1].items.append(item)
                } else {
                    groups.append(LegacyIngestSourceGroup(jobID: id, group: group, items: [item]))
                }
            }
            return groups
        }
        var index: [String: [LegacyIngestSourceGroup]] = [:]
        for group in groups {
            let paths = Set(group.items.map { $0.source.resolvingSymlinksInPath().path })
            for path in paths { index[path, default: []].append(group) }
        }
        return index
    }

    func unfinished(kind: FileJobKind?, batchesOnly: Bool = false, includePendingReports: Bool = false) throws -> [FileJob] {
        try ensureSummaryProjection()
        let publication = batchesOnly ? "IN ('applying','reversing')" : "NOT IN ('reversed','retained')"
        // A late Stop can leave all files verified and the terminal Log event pending.
        let pending = includePendingReports ? """
            OR (\(Self.ingestPredicate)
                AND (SELECT json_extract(CAST(i.payload AS TEXT), '$.ingestReportPending')
                     FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0) = 1)
            """ : ""
        let kindFilter = kind.map { " AND j.kind = '\($0.rawValue)'" } ?? ""
        return try list("""
            SELECT j.id, j.kind, j.created, s.manual_ingest FROM file_job_summaries AS s JOIN file_jobs AS j ON j.id = s.job_id
            WHERE (
                (s.completed_count < s.total_count
                 AND COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.batchPublication')
                               FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), '') \(publication))
                \(pending)
              )\(kindFilter)
              AND COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.reviewHistoryReplay')
                    FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), 0) = 0
            ORDER BY j.created DESC, j.rowid
            """)
    }

    func list(_ sql: String) throws -> [FileJob] {
        try statement(sql) { stmt in
            var results: [FileJob] = []
            while try next(stmt) {
                results.append(try decodedJob(header(stmt), manualIngest: sqlite3_column_int(stmt, 3) != 0))
            }
            return results
        }
    }

    func load(_ id: UUID) throws -> FileJob? {
        let marker = try manualIngestColumn()
        let sql = "SELECT id, kind, created, \(marker) FROM file_jobs WHERE id = ?"
        if !isReadOnly {
            return try statement(sql) { stmt in
                try bind(id.uuidString, to: stmt, at: 1)
                return try next(stmt) ? decodedJob(header(stmt), manualIngest: sqlite3_column_int(stmt, 3) != 0) : nil
            }
        }
        let record = try statement(sql) { stmt -> (JobHeader, Bool, [Data])? in
            try bind(id.uuidString, to: stmt, at: 1)
            guard try next(stmt) else { return nil }
            let header = try header(stmt)
            return (header, sqlite3_column_int(stmt, 3) != 0, try readPayloads(for: header.id) { $0 })
        }
        // Release the SQLite read lock before decoding the selected job.
        guard let (header, manualIngest, payloads) = record else { return nil }
        let decoder = JSONDecoder()
        let items = try payloads.map { payload in
            try Task.checkCancellation()
            return try decoder.decode(FileJobItem.self, from: payload)
        }
        return FileJob(id: header.id, kind: header.kind, createdAt: header.createdAt, items: items,
                       recordedManualIngest: manualIngest)
    }

    private func manualIngestColumn() throws -> String {
        // An older writer can omit this item field when it re-encodes a status update.
        if try summaryProjectionExists() {
            return "COALESCE((SELECT manual_ingest FROM file_job_summaries WHERE job_id = file_jobs.id), 0)"
        }
        return "0"
    }

    func summaries(migrating: Bool) throws -> [FileJobSummary] {
        try Task.checkCancellation()
        if migrating { try ensureSummaryProjection() }
        let projection = try summaryProjectionExists() ? "file_job_summaries" : "(\(Self.summaryBackfillSQL))"
        return try statement("""
            SELECT \(Self.summaryColumns)
            FROM file_jobs AS j JOIN \(projection) AS s ON j.id = s.job_id
            WHERE COALESCE((SELECT json_extract(CAST(i.payload AS TEXT), '$.reviewHistoryReplay')
                    FROM file_job_items AS i WHERE i.job_id = j.id AND i.ordinal = 0), 0) = 0
            ORDER BY j.created DESC, j.rowid
            """) { stmt in
            var results: [FileJobSummary] = []
            while try next(stmt) {
                try Task.checkCancellation()
                results.append(try summary(stmt))
            }
            return results
        }
    }

    func insert(_ job: FileJob) throws {
        try ensureSummaryProjection()
        if !job.ingestSourceReceipts.isEmpty { try ensureIngestSourceProjection() }
        try transaction {
            if let prior = job.items.first?.continuedFrom, try stoppedIngestSummary()?.id != prior {
                throw FileOperationError.invalidRecipe
            }
            try statement("INSERT INTO file_jobs(id, kind, created) VALUES (?, ?, ?)") { stmt in
                try bind(job.id.uuidString, to: stmt, at: 1)
                try bind(job.kind.rawValue, to: stmt, at: 2)
                try check(sqlite3_bind_double(stmt, 3, job.createdAt.timeIntervalSince1970))
                try done(stmt)
            }
            try statement("INSERT INTO file_job_items(id, job_id, ordinal, payload) VALUES (?, ?, ?, ?)") { stmt in
                for (ordinal, item) in job.items.enumerated() {
                    try bind(item.id.uuidString, to: stmt, at: 1)
                    try bind(job.id.uuidString, to: stmt, at: 2)
                    try check(sqlite3_bind_int64(stmt, 3, Int64(ordinal)))
                    try bind(item, to: stmt, at: 4)
                    try done(stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
            if !job.ingestSourceReceipts.isEmpty {
                let itemsByGroup = Dictionary(grouping: job.items, by: \.group)
                try insertIngestSourceRecords(job.ingestSourceReceipts.map { group, receipt in
                    IngestJournalSourceRecord(jobID: job.id, group: group, receipt: receipt, route: job.ingestSourceRoute,
                                              itemIDs: itemsByGroup[group, default: []].map(\.id))
                })
            }
        }
    }

    func promoteIngestSourceRecords(_ records: [IngestJournalSourceRecord]) throws {
        guard !records.isEmpty else { return }
        try ensureIngestSourceProjection()
        try transaction { try insertIngestSourceRecords(records) }
    }

    private func insertIngestSourceRecords(_ records: [IngestJournalSourceRecord]) throws {
        guard !records.isEmpty else { return }
        let encoder = JSONEncoder()
        try statement("""
            INSERT INTO file_ingest_source_receipts (job_id, capture_group, source_key, payload)
            VALUES (?, ?, ?, ?) ON CONFLICT(job_id, capture_group) DO NOTHING
            """) { stmt in
            for record in records {
                try Task.checkCancellation()
                try bind(record.jobID.uuidString, to: stmt, at: 1)
                try check(sqlite3_bind_int64(stmt, 2, Int64(record.group)))
                try bind(record.receipt.sourceKey, to: stmt, at: 3)
                let data = try encoder.encode(IngestJournalSourcePayload(receipt: record.receipt, route: record.route,
                                                                       itemIDs: record.itemIDs))
                try bind(data, to: stmt, at: 4)
                try done(stmt)
                try check(sqlite3_reset(stmt))
                try check(sqlite3_clear_bindings(stmt))
            }
        }
    }

    private static let updateItemSQL = "UPDATE file_job_items SET payload = ? WHERE id = ? AND job_id = ?"

    func update(_ item: FileJobItem, jobID: UUID) throws {
        try ensureSummaryProjection()
        try statement(Self.updateItemSQL) { stmt in
            try update(item, jobID: jobID, using: stmt)
        }
    }

    func updateBatch(_ items: [FileJobItem], jobID: UUID) throws {
        if items.count == 1, let item = items.first {
            try update(item, jobID: jobID)
            return
        }
        try ensureSummaryProjection()
        try transaction {
            try statement(Self.updateItemSQL) { stmt in
                for item in items {
                    try update(item, jobID: jobID, using: stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
        }
    }

    func update(_ item: FileJobItem, jobID: UUID, using stmt: OpaquePointer) throws {
        try bind(item, to: stmt, at: 1)
        try bind(item.id.uuidString, to: stmt, at: 2)
        try bind(jobID.uuidString, to: stmt, at: 3)
        try done(stmt)
        guard sqlite3_changes(connection) == 1 else { throw FileOperationError.journal("Missing job item.") }
    }

    private func summaryProjectionExists() throws -> Bool {
        if !hasSummaryProjection {
            hasSummaryProjection = try statement("""
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'file_job_summaries'
                """) { try next($0) }
        }
        return hasSummaryProjection
    }

    private func ensureSummaryProjection() throws {
        guard try !summaryProjectionExists() else { return }
        try transaction {
            // Another writer can complete the migration while we wait for its transaction.
            guard try !summaryProjectionExists() else { return }
            try execute(Self.summarySchema)
            try execute("INSERT INTO file_job_summaries \(Self.summaryBackfillSQL)")
            try execute(Self.summaryTriggers)
        }
        hasSummaryProjection = true
    }

    private func ingestSourceProjectionExists() throws -> Bool {
        if !hasIngestSourceProjection {
            hasIngestSourceProjection = try statement("""
                SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'file_ingest_source_receipts'
                """) { try next($0) }
        }
        return hasIngestSourceProjection
    }

    private func ensureIngestSourceProjection() throws {
        guard try !ingestSourceProjectionExists() else { return }
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS file_ingest_source_receipts (
                    job_id TEXT NOT NULL REFERENCES file_jobs(id),
                    capture_group INTEGER NOT NULL,
                    source_key TEXT NOT NULL,
                    payload BLOB NOT NULL,
                    PRIMARY KEY(job_id, capture_group)
                );
                CREATE INDEX IF NOT EXISTS file_ingest_source_lookup ON file_ingest_source_receipts(source_key);
                """)
        }
        hasIngestSourceProjection = true
    }

    private static let summarySchema = """
        CREATE TABLE file_job_summaries (
            job_id TEXT PRIMARY KEY REFERENCES file_jobs(id),
            total_count INTEGER NOT NULL DEFAULT 0,
            completed_count INTEGER NOT NULL DEFAULT 0,
            failed_count INTEGER NOT NULL DEFAULT 0,
            primary_destination TEXT,
            backup_destination TEXT,
            manual_photo_copy INTEGER NOT NULL DEFAULT 0,
            copy_finish_action TEXT,
            ingest_finish_action TEXT,
            auto_ingest_rule_id TEXT,
            manual_ingest INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX file_job_summaries_unfinished ON file_job_summaries(job_id)
            WHERE completed_count < total_count;
        """

    private static let summaryBackfillSQL = """
        WITH item_counts AS (
            SELECT job_id, COUNT(*) AS total,
                   SUM(json_extract(CAST(payload AS TEXT), '$.status') = 'complete') AS completed,
                   SUM(json_extract(CAST(payload AS TEXT), '$.status') = 'failed') AS failed,
                   MIN(CASE WHEN json_extract(CAST(payload AS TEXT), '$.role') IN ('primary', 'rename')
                            THEN ordinal END) AS primary_ordinal,
                   MIN(CASE WHEN json_extract(CAST(payload AS TEXT), '$.role') = 'backup'
                            THEN ordinal END) AS backup_ordinal
            FROM file_job_items GROUP BY job_id
        )
        SELECT j.id AS job_id, COALESCE(c.total, 0) AS total_count, COALESCE(c.completed, 0) AS completed_count,
               COALESCE(c.failed, 0) AS failed_count,
               json_extract(CAST(p.payload AS TEXT), '$.destination') AS primary_destination,
               json_extract(CAST(b.payload AS TEXT), '$.destination') AS backup_destination,
               COALESCE(json_extract(CAST(f.payload AS TEXT), '$.manualPhotoCopy'), 0) AS manual_photo_copy,
               json_extract(CAST(f.payload AS TEXT), '$.copyFinishAction') AS copy_finish_action,
               json_extract(CAST(f.payload AS TEXT), '$.ingestFinishAction') AS ingest_finish_action,
               json_extract(CAST(f.payload AS TEXT), '$.autoIngestRuleID') AS auto_ingest_rule_id,
               COALESCE(json_extract(CAST(f.payload AS TEXT), '$.manualIngest'), 0) AS manual_ingest
        FROM file_jobs AS j
        LEFT JOIN item_counts AS c ON c.job_id = j.id
        LEFT JOIN file_job_items AS p ON p.job_id = j.id AND p.ordinal = c.primary_ordinal
        LEFT JOIN file_job_items AS b ON b.job_id = j.id AND b.ordinal = c.backup_ordinal
        LEFT JOIN file_job_items AS f ON f.job_id = j.id AND f.ordinal = 0
        """

    // Item roles and finish actions are fixed at insertion. Only the item status changes while a job runs.
    // Triggers keep summary updates in the same transaction, including writes from older app builds.
    private static let summaryTriggers = """
        CREATE TRIGGER file_job_summary_insert AFTER INSERT ON file_jobs
        BEGIN
            INSERT INTO file_job_summaries(job_id) VALUES (NEW.id);
        END;
        CREATE TRIGGER file_job_summary_item_insert AFTER INSERT ON file_job_items
        BEGIN
            UPDATE file_job_summaries
            SET total_count = total_count + 1,
                completed_count = completed_count + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'complete', 0),
                failed_count = failed_count + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'failed', 0),
                primary_destination = COALESCE(primary_destination, CASE
                    WHEN json_extract(CAST(NEW.payload AS TEXT), '$.role') IN ('primary', 'rename')
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.destination') END),
                backup_destination = COALESCE(backup_destination, CASE
                    WHEN json_extract(CAST(NEW.payload AS TEXT), '$.role') = 'backup'
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.destination') END),
                manual_photo_copy = CASE WHEN NEW.ordinal = 0
                    THEN COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.manualPhotoCopy'), 0) ELSE manual_photo_copy END,
                manual_ingest = CASE WHEN NEW.ordinal = 0
                    THEN COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.manualIngest'), 0) ELSE manual_ingest END,
                copy_finish_action = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.copyFinishAction') ELSE copy_finish_action END,
                ingest_finish_action = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.ingestFinishAction') ELSE ingest_finish_action END,
                auto_ingest_rule_id = CASE WHEN NEW.ordinal = 0
                    THEN json_extract(CAST(NEW.payload AS TEXT), '$.autoIngestRuleID') ELSE auto_ingest_rule_id END
            WHERE job_id = NEW.job_id;
        END;
        CREATE TRIGGER file_job_summary_item_status AFTER UPDATE OF payload ON file_job_items
        WHEN json_extract(CAST(OLD.payload AS TEXT), '$.status') IS NOT json_extract(CAST(NEW.payload AS TEXT), '$.status')
        BEGIN
            UPDATE file_job_summaries
            SET completed_count = completed_count
                    + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'complete', 0)
                    - COALESCE(json_extract(CAST(OLD.payload AS TEXT), '$.status') = 'complete', 0),
                failed_count = failed_count
                    + COALESCE(json_extract(CAST(NEW.payload AS TEXT), '$.status') = 'failed', 0)
                    - COALESCE(json_extract(CAST(OLD.payload AS TEXT), '$.status') = 'failed', 0)
            WHERE job_id = NEW.job_id;
        END;
        """

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private typealias JobHeader = (id: UUID, kind: FileJobKind, createdAt: Date)

    private func header(_ stmt: OpaquePointer) throws -> JobHeader {
        guard let rawID = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: rawID)),
              let rawKind = sqlite3_column_text(stmt, 1), let kind = FileJobKind(rawValue: String(cString: rawKind)) else {
            throw FileOperationError.journal("Invalid job record.")
        }
        let date = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        return (id, kind, date)
    }

    private func readPayloads<Value>(for id: UUID, transform: (Data) throws -> Value) throws -> [Value] {
        try statement("SELECT payload FROM file_job_items WHERE job_id = ? ORDER BY ordinal") { itemStmt in
            try bind(id.uuidString, to: itemStmt, at: 1)
            var items: [Value] = []
            while try next(itemStmt) {
                if isReadOnly { try Task.checkCancellation() }
                guard let bytes = sqlite3_column_blob(itemStmt, 0) else {
                    throw FileOperationError.journal("Invalid job item.")
                }
                let size = Int(sqlite3_column_bytes(itemStmt, 0))
                items.append(try transform(Data(bytes: bytes, count: size)))
            }
            return items
        }
    }

    private func decodedJob(_ header: JobHeader, manualIngest: Bool) throws -> FileJob {
        let decoder = JSONDecoder()
        let items = try readPayloads(for: header.id) { try decoder.decode(FileJobItem.self, from: $0) }
        return FileJob(id: header.id, kind: header.kind, createdAt: header.createdAt, items: items,
                       recordedManualIngest: manualIngest)
    }

    func summary(_ stmt: OpaquePointer) throws -> FileJobSummary {
        let header = try header(stmt)
        let total = Int(sqlite3_column_int64(stmt, 3))
        let completed = Int(sqlite3_column_int64(stmt, 4))
        let failed = Int(sqlite3_column_int64(stmt, 5))
        let primary = try optionalColumn(stmt, 6) { URL(string: $0)?.deletingLastPathComponent() }
        let backup = try optionalColumn(stmt, 7) { URL(string: $0)?.deletingLastPathComponent() }
        let copyFinish = try optionalColumn(stmt, 9, PhotoCopyFinishAction.init(rawValue:))
        let ingestFinish = try optionalColumn(stmt, 10, IngestFinishAction.init(rawValue:))
        let ruleID = try optionalColumn(stmt, 11, UUID.init(uuidString:))
        guard completed >= 0, failed >= 0, total >= completed, total - completed >= failed else {
            throw FileOperationError.journal("Invalid transfer summary counts.")
        }
        return FileJobSummary(id: header.id, kind: header.kind, createdAt: header.createdAt,
                              completedCount: completed, failedCount: failed, totalCount: total,
                              primaryDirectory: primary, backupDirectory: backup,
                              purpose: FileJobPurpose(kind: header.kind, photoCopy: sqlite3_column_int(stmt, 8) != 0,
                                                      copyFinish: copyFinish != nil, manualIngest: sqlite3_column_int(stmt, 12) != 0,
                                                      ingestFinish: ingestFinish != nil, automatic: ruleID != nil),
                              copyFinishAction: copyFinish, ingestFinishAction: ingestFinish, autoIngestRuleID: ruleID)
    }

    private func optionalColumn<Value>(_ stmt: OpaquePointer, _ column: Int32, _ parse: (String) -> Value?) throws -> Value? {
        guard let raw = sqlite3_column_text(stmt, column) else { return nil }
        guard let value = parse(String(cString: raw)) else { throw FileOperationError.journal("Invalid transfer summary.") }
        return value
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &stmt, nil))
        guard let stmt else { throw FileOperationError.journal("Could not prepare a statement.") }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(connection, sql, nil, nil, nil))
    }

    private func bind(_ text: String, to stmt: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text(stmt, index, text, -1, transient))
    }

    private func bind(_ item: FileJobItem, to stmt: OpaquePointer, at index: Int32) throws {
        try bind(JSONEncoder().encode(item), to: stmt, at: index)
    }

    private func bind(_ payload: Data, to stmt: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try payload.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(bytes.count), transient))
        }
    }

    func next(_ stmt: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(stmt)
        if status == SQLITE_ROW { return true }
        try check(status, expected: SQLITE_DONE)
        return false
    }

    private func done(_ stmt: OpaquePointer) throws {
        try check(sqlite3_step(stmt), expected: SQLITE_DONE)
    }

    func check(_ status: Int32, expected: Int32 = SQLITE_OK) throws {
        guard status == expected else {
            if isReadOnly, status == SQLITE_BUSY || status == SQLITE_INTERRUPT {
                try Task.checkCancellation()
            }
            throw FileOperationError.journal(String(cString: sqlite3_errmsg(connection)))
        }
    }
}

final class JournalExecutionLease {
    let descriptor: Int32

    init(url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw ioError(url) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            throw FileOperationError.journal("A file operation is already running in another window or process.")
        }
        self.descriptor = descriptor
    }

    deinit { _ = close(descriptor) }
}
