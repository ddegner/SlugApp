import Dispatch
import Foundation
import SQLite3
import Testing
@testable import FrameReviewCore

struct TransferHistoryTests {
    @Test func summaryCountsRetainFailedCompanionWithoutReplay() async throws {
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let raw = try fixture.photo("Frame.ARW")
        let sidecar = try fixture.photo("Frame.xmp")
        let other = try fixture.photo("Another.JPG")
        let failing = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == sidecar, case .beforePublish = checkpoint { throw Fault.interrupted }
        }
        let finished = try await failing.planCopy(groups: [[other]], primary: fixture.output)
        let partial = try await failing.planCopy(groups: [[raw, sidecar]], primary: fixture.output)
        let completed = try await failing.run(jobID: finished.id)
        let failed = try await failing.run(jobID: partial.id)

        #expect(try await failing.jobSummaries() == [failed.summary, completed.summary])
        #expect(failed.summary.completedCount == 1)
        #expect(failed.summary.failedCount == 1)
        #expect(failed.summary.totalCount == 2)
        #expect(failed.summary.primaryDirectory == fixture.output)
        #expect(!failed.summary.isComplete)
        let unfinished = try await failing.unfinishedJobs()
        #expect(unfinished.map(\.id) == [partial.id])
        #expect(unfinished.first?.items.map(\.status) == [.complete, .failed])

        let relaunched = try FileOperations(journalURL: fixture.journal)
        await #expect(throws: FileOperationError.self) { _ = try await relaunched.run(jobID: partial.id) }
        #expect(try await relaunched.unfinishedJobs().map(\.id) == [partial.id])
        #expect(try await relaunched.historyReader.jobSummaries() == [failed.summary, completed.summary])
    }

    @Test func legacyPurposeAndEncodedDestinationNamesSurviveReadOnlyLookupAndMigration() async throws {
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let writer = try FileOperations(journalURL: fixture.journal)
        let copyFile = try fixture.photo("Copy.JPG")
        let ingestFile = try fixture.photo("Ingest.JPG")
        let manualFile = try fixture.photo("Manual.JPG")
        let manualSidecar = try fixture.photo("Manual.xmp")
        let legacyCopyFile = try fixture.photo("Legacy Copy.JPG")
        let renameFile = try fixture.photo("Rename.JPG")
        let destinationAlias = fixture.root.appending(path: "Alias for Output")
        try FileManager.default.createSymbolicLink(at: destinationAlias, withDestinationURL: fixture.output)
        let copy = try await writer.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [copyFile])], destination: destinationAlias, subfolder: "Café # %",
            conflicts: .fail)
        let copyJob = try await writer.confirmPhotoCopy(copy, after: .reveal)
        let ruleID = UUID()
        let automatic = try await writer.previewIngest(
            groups: [IngestGroup(files: [ingestFile], relativeDirectory: ["Automatic # é"])], primary: fixture.output)
        let automaticJob = try await writer.confirmIngest(automatic, after: .openAtCompletionInBackground, autoIngestRuleID: ruleID)
        let manual = try await writer.previewIngest(groups: [IngestGroup(files: [manualFile, manualSidecar])], primary: fixture.output)
        let manualJob = try await writer.confirmIngest(manual)
        let legacyCopy = try await writer.planCopy(groups: [[legacyCopyFile]], primary: fixture.output)
        let renameJob = try await writer.planRename(groups: [[renameFile]], recipe: RenameRecipe(prefix: "New-"))
        let backupDirectory = fixture.root.appending(path: "Backup # ", directoryHint: .isDirectory)
        let backupFile = backupDirectory.appending(path: "Manual.xmp")

        // Remove the projection to reproduce a journal made by the previous app. Earlier Copy Photos
        // could be identified by a finish action alone.
        try fixture.execute("""
            DROP TRIGGER file_job_summary_insert;
            DROP TRIGGER file_job_summary_item_insert;
            DROP TRIGGER file_job_summary_item_status;
            DROP TABLE file_job_summaries;
            UPDATE file_job_items SET payload = CAST(json_remove(CAST(payload AS TEXT), '$.manualPhotoCopy') AS BLOB)
            WHERE job_id = '\(copyJob.id.uuidString)' AND ordinal = 0;
            UPDATE file_job_items
            SET payload = CAST(json_set(CAST(payload AS TEXT), '$.role', 'backup', '$.destination', '\(backupFile.absoluteString)') AS BLOB)
            WHERE job_id = '\(manualJob.id.uuidString)' AND ordinal = 1;
            """)
        let reader = try FileOperations(journalURL: fixture.journal)
        let legacy = try await reader.historyReader.jobSummaries()
        #expect(try !fixture.hasProjection())
        let copySummary = try #require(legacy.first { $0.id == copyJob.id })
        #expect(copySummary.isPhotoCopy)
        #expect(copySummary.copyFinishAction == .reveal)
        #expect(!copySummary.isIngest)
        #expect(copySummary.primaryDirectory?.absoluteString == copyJob.summary.primaryDirectory?.absoluteString)
        #expect(copySummary.primaryDirectory?.deletingLastPathComponent() == fixture.output)

        let automaticSummary = try #require(legacy.first { $0.id == automaticJob.id })
        #expect(automaticSummary.isIngest)
        #expect(!automaticSummary.isManualIngest)
        #expect(automaticSummary.autoIngestRuleID == ruleID)
        #expect(automaticSummary.ingestFinishAction == .openAtCompletionInBackground)
        #expect(automaticSummary.primaryDirectory?.absoluteString == automaticJob.summary.primaryDirectory?.absoluteString)
        let manualSummary = try #require(legacy.first { $0.id == manualJob.id })
        #expect(manualSummary.isManualIngest)
        #expect(manualSummary.backupDirectory == backupDirectory)
        let unmarkedSummary = try #require(legacy.first { $0.id == legacyCopy.id })
        #expect(!unmarkedSummary.isIngest)
        #expect(!unmarkedSummary.isManualIngest)
        #expect(!unmarkedSummary.isPhotoCopy)
        #expect(legacy.first { $0.id == renameJob.id }?.isIngest == false)
        #expect(legacy.first { $0.id == renameJob.id }?.primaryDirectory == fixture.source)

        let expected: [UUID: JobLogWorkflow] = [
            legacyCopy.id: .copyPhotos, copyJob.id: .copyPhotos, automaticJob.id: .autoIngest,
            manualJob.id: .ingest, renameJob.id: .rename
        ]
        for summary in legacy {
            #expect(summary.workflow == expected[summary.id])
            #expect(try await reader.historyReader.job(id: summary.id)?.summary.workflow == summary.workflow)
        }
        let journal = try OperationJournal(url: fixture.journal, readOnly: true)
        let expectedIngests = Set([automaticJob.id, manualJob.id])
        #expect(try Set(journal.ingestJobs().map(\.id)) == expectedIngests)
        #expect(try await reader.jobSummaries() == legacy)
        #expect(try Set(journal.ingestJobs().map(\.id)) == expectedIngests)
        #expect(try fixture.hasProjection())
        #expect(try await reader.historyReader.jobSummaries() == legacy)
        #expect(try await reader.unfinishedJobs().map(\.id) == legacy.map(\.id))

        // An older writer's payload encoder has no manualIngest key and drops it on update.
        try fixture.execute("""
            UPDATE file_job_items
            SET payload = CAST(json_set(json_remove(CAST(payload AS TEXT), '$.manualIngest'), '$.status', 'failed') AS BLOB)
            WHERE job_id = '\(manualJob.id.uuidString)' AND ordinal = 0;
            """)
        let updated = try #require(try await reader.historyReader.jobSummaries().first { $0.id == manualJob.id })
        #expect(updated.isManualIngest)
        #expect(updated.failedCount == 1)
        #expect(try await reader.historyReader.job(id: manualJob.id)?.summary == updated)
        #expect(try await reader.unfinishedJobs().first { $0.id == manualJob.id }?.summary == updated)
    }

    @Test func summaryAndRecoveryDoNotDecodeCompletedJobPayloads() async throws {
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let service = try FileOperations(journalURL: fixture.journal)
        let done = try await service.planCopy(groups: [[fixture.photo("Done.JPG")]], primary: fixture.output)
        let pending = try await service.planCopy(groups: [[fixture.photo("Pending.JPG")]], primary: fixture.output)
        let completed = try await service.run(jobID: done.id)
        let source = try fixture.photo("Ingest.JPG")
        let ingest = try await service.previewIngest(groups: [IngestGroup(files: [source])], primary: fixture.output)
        let ingestJob = try await service.confirmIngest(ingest)
        let verified = try await service.run(jobID: ingestJob.id)
        // The scalar status and destination are intact. Full job decoding would fail on the removed field.
        try fixture.execute("""
            UPDATE file_job_items SET payload = CAST(json_remove(CAST(payload AS TEXT), '$.sourceVersion') AS BLOB)
            WHERE job_id = '\(done.id.uuidString)';
            """)

        #expect(try await service.jobSummaries().last == completed.summary)
        #expect(try await service.unfinishedJobs().map(\.id) == [pending.id])
        #expect(try await service.verifiedIngestOutputs(for: [source, completed.items[0].source])
                == [source.path: verified.items[0].destination])
        await #expect(throws: DecodingError.self) { try await service.historyReader.job(id: done.id) }
    }

    @Test func historyReaderCanOpenAWriteProtectedJournal() async throws {
        guard geteuid() != 0 else { return }
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: [[fixture.photo("Finished.JPG")]], primary: fixture.output)
        let complete = try await service.run(jobID: plan.id)
        let original = try Data(contentsOf: fixture.journal)

        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.journal.path)
        try #require(!FileManager.default.isWritableFile(atPath: fixture.journal.path))
        #expect(try await service.historyReader.jobSummaries() == [complete.summary])
        #expect(try await service.historyReader.job(id: plan.id)?.summary == complete.summary)
        #expect(try Data(contentsOf: fixture.journal) == original)
    }

    @Test func historyReaderCanFetchAnOldJobWhileTransferExecutorIsOccupied() async throws {
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let finished = try fixture.photo("Finished.JPG")
        let blocked = try fixture.photo("Blocked.JPG")
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let held = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.source == blocked, case .beforePublish = checkpoint else { return }
            entered.continuation.yield(())
            guard release.wait(timeout: .now() + 5) == .success else { throw Fault.interrupted }
        }
        let old = try await held.planCopy(groups: [[finished]], primary: fixture.output)
        let complete = try await held.run(jobID: old.id)
        let active = try await held.planCopy(groups: [[blocked]], primary: fixture.output)
        let transfer = Task { try await held.run(jobID: active.id) }
        defer {
            release.signal()
            entered.continuation.finish()
        }
        var checkpoints = entered.stream.makeAsyncIterator()
        _ = await checkpoints.next()

        #expect(try await held.historyReader.job(id: old.id)?.summary == complete.summary)
        let duringRun = try await held.historyReader.jobSummaries()
        #expect(duringRun.first?.completedCount == 0)
        #expect(duringRun.last?.isComplete == true)
        release.signal()
        #expect(try await transfer.value.isComplete)
    }

    @Test func cancelledSelectionStopsWaitingOnAnExclusiveJournalLock() async throws {
        let fixture = try TransferHistoryFixture()
        defer { fixture.remove() }
        let service = try FileOperations(journalURL: fixture.journal)
        let old = try await service.planCopy(groups: [[fixture.photo("Old.JPG")]], primary: fixture.output)
        let newest = try await service.planCopy(groups: [[fixture.photo("Newest.JPG")]], primary: fixture.output)
        let reader = service.historyReader
        #expect(try await reader.job(id: old.id)?.id == old.id)

        let lock = try ExclusiveJournalLock(journal: fixture.journal)
        let oldStarted = AsyncStream<Void>.makeStream()
        let oldRequest = Task { try await read(old.id, with: reader, waiting: oldStarted.continuation) }
        var oldWait = oldStarted.stream.makeAsyncIterator()
        try #require(await oldWait.next() != nil)
        // The lock stays held through cancellation, well below the reader's uninterruptible retry budget.
        let cancelledAt = ContinuousClock.now
        oldRequest.cancel()
        await #expect(throws: CancellationError.self) { try await oldRequest.value }
        #expect(cancelledAt.duration(to: .now) < .seconds(2))

        let newestStarted = AsyncStream<Void>.makeStream()
        let newestRequest = Task { try await read(newest.id, with: reader, waiting: newestStarted.continuation) }
        var newestWait = newestStarted.stream.makeAsyncIterator()
        try #require(await newestWait.next() != nil)
        try lock.release()
        #expect(try await newestRequest.value?.items.first?.source.lastPathComponent == "Newest.JPG")
    }

    private func read(_ id: UUID, with reader: FileTransferHistoryReader,
                      waiting signal: AsyncStream<Void>.Continuation) async throws -> FileJob? {
        defer { signal.finish() }
        return try await FileTransferHistoryReader.$onJournalWait.withValue({
            signal.yield()
            signal.finish()
        }) {
            try await reader.job(id: id)
        }
    }

    private enum Fault: Error { case interrupted }
}

private final class ExclusiveJournalLock {
    private let database: OpaquePointer

    init(journal: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(journal.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw FileOperationError.journal("Could not open the test journal for an exclusive lock.")
        }
        guard sqlite3_exec(connection, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(connection)
            throw FileOperationError.journal("Could not acquire the test journal's exclusive lock.")
        }
        database = connection
    }

    deinit { sqlite3_close(database) }

    func release() throws {
        guard sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK else {
            throw FileOperationError.journal("Could not release the test journal's exclusive lock.")
        }
    }
}

private struct TransferHistoryFixture {
    let root: URL
    let source: URL
    let output: URL
    let journal: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        source = root.appending(path: "Source", directoryHint: .isDirectory)
        output = root.appending(path: "Output", directoryHint: .isDirectory)
        journal = root.appending(path: "Transfers.sqlite")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    func photo(_ name: String) throws -> URL {
        let photo = source.appending(path: name)
        try Data(name.utf8).write(to: photo)
        return photo
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func execute(_ sql: String) throws {
        try withDatabase(SQLITE_OPEN_READWRITE) { database in
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
                throw FileOperationError.journal(String(cString: sqlite3_errmsg(database)))
            }
        }
    }

    func hasProjection() throws -> Bool {
        try withDatabase(SQLITE_OPEN_READONLY) { database in
            var stmt: OpaquePointer?
            let sql = "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'file_job_summaries'"
            guard sqlite3_prepare_v2(database, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw FileOperationError.journal(String(cString: sqlite3_errmsg(database)))
            }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW
        }
    }

    private func withDatabase<Result>(_ mode: Int32, _ read: (OpaquePointer) throws -> Result) throws -> Result {
        var database: OpaquePointer?
        guard sqlite3_open_v2(journal.path, &database, mode, nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw FileOperationError.journal("Unable to open the test journal.")
        }
        defer { sqlite3_close(database) }
        return try read(database)
    }
}
