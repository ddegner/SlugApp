import AppKit
import FrameReviewCore
import SQLite3
import Testing
@testable import FrameReviewApp

@MainActor
struct TransferLogWorkflowTests {
    @Test func jobCatalogRetainsTransfersWithoutEventsAndCurrentTransferDoesNotStealFocus() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let complete = try await operations.planCopy(groups: [[fixture.photo("Completed.JPG")]], primary: fixture.output)
        _ = try await operations.run(jobID: complete.id)
        let first = try await operations.planCopy(groups: [[fixture.photo("First.JPG")]], primary: fixture.output)
        let second = try await operations.planCopy(groups: [[fixture.photo("Second.JPG")]], primary: fixture.output)
        let summaries = try await operations.historyReader.jobSummaries()
        let catalog = JobLogCatalog(transfers: summaries.map(JobLogCatalog.transfer))

        let emptyLog = await workspace.jobLog.snapshot()
        #expect(emptyLog.jobs.isEmpty)
        let jobs = catalog.jobs(in: emptyLog, currentTransfer: nil, currentExports: [])
        #expect(Set(jobs.map(\.id)) == [complete.id, first.id, second.id])
        #expect(jobs.first { $0.id == complete.id }?.destination == fixture.output.lastPathComponent)

        let reviewWindow = NSWindow()
        let logWindow = NSWindow()
        workspace.jobLogWindow = logWindow
        defer { workspace.jobLogWindowDidClose() }
        workspace.openJobLog(jobID: complete.id)
        #expect(workspace.permitsReviewInteraction(in: reviewWindow))
        #expect(!workspace.permitsReviewInteraction(in: logWindow))

        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.retry(second)
        let run = try #require(workspace.transferTask)
        #expect(workspace.currentJob?.id == second.id)
        #expect(workspace.displayedJobStatus?.phase == .running)
        #expect(workspace.displayedJobStatus?.canStop == true)
        #expect(workspace.jobLogRequest.jobID == complete.id)
        await run.value
        await workspace.historyTask?.value
        let saved = try #require(try await workspace.readTransferRecovery(jobID: complete.id))
        #expect(saved.job.isComplete)
        #expect(saved.primary.verified == 1 && saved.primary.total == 1)
        #expect(saved.unfinishedFiles.isEmpty)
        #expect(workspace.jobLogRequest.jobID == complete.id)
    }

    @Test func rejectedInitialJournalWriteHasALogErrorButNoRecoveryActions() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("NotAdmitted.JPG")
        let plan = try await operations.previewCopy(groups: [[photo]], primary: fixture.output)
        workspace.refreshHistory()
        await workspace.historyTask?.value

        // Reject a file row after the job insert to exercise rollback of the real journal transaction.
        let journal = fixture.root.appending(path: "Support/Transfers.sqlite")
        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(journal.path, &database, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(database) }
        try #require(openStatus == SQLITE_OK)
        try #require(sqlite3_exec(database, """
            CREATE TRIGGER reject_fixture_transfer BEFORE INSERT ON file_job_items
            WHEN NEW.job_id = '\(plan.id.uuidString)'
            BEGIN SELECT RAISE(ABORT, 'Fixture rejected initial journal write'); END;
            """, nil, nil, nil) == SQLITE_OK)

        let draft = TransferDraft(purpose: .ingest, prefix: "")
        let run = try #require(workspace.startConfirmedTransfer(draft, job: plan))
        #expect(workspace.currentJobSummary == nil)
        await run.value
        await workspace.historyTask?.value

        let result = try #require(workspace.displayedJobStatus)
        #expect(result.id == plan.id)
        #expect(result.phase == .needsAttention)
        #expect(result.message?.contains("Fixture rejected initial journal write") == true)
        #expect(!result.canStop)
        #expect(!workspace.runningTransfer)
        #expect(workspace.currentJobSummary == nil)
        #expect(workspace.jobLeases[plan.id] == nil)
        #expect(workspace.transferReservations?[plan.id] == nil)
        #expect(try await operations.historyReader.jobSummaries().isEmpty)
        #expect(try Data(contentsOf: photo) == Data("NotAdmitted.JPG".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)

        workspace.openJobLog(jobID: result.id)
        #expect(workspace.jobLogRequest.jobID == plan.id)
        #expect(try await workspace.readTransferRecovery(jobID: plan.id) == nil)
        await workspace.jobLog.flush()
        let reopenedLog = JobLog(fileURL: fixture.root.appending(path: "Support/Jobs.log"))
        let entries = await reopenedLog.snapshot(matching: .init(jobID: plan.id)).entries
        #expect(entries.map(\.severity) == [.error])
        #expect(entries.map(\.message) == [result.message])
    }

    @Test func reconnectChecksTheRecordedFolderAndSharesTheGrantAcrossNestedDestinations() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let jobID = UUID()
        let folder = fixture.output.appending(path: "20261126_Test", directoryHint: .isDirectory)
        let nested = folder.appending(path: "Camera 1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        let rejected = workspace.reconnectTransferGrant(fixture.source, covering: folder, jobID: jobID)
        #expect(workspace.jobLeases[jobID] == nil)
        #expect(rejected.contains(folder.lastPathComponent))
        #expect(throws: FolderAccessError.self) { try workspace.access.authorization(for: fixture.source) }

        _ = workspace.reconnectTransferGrant(fixture.output, covering: folder, jobID: jobID)
        #expect(workspace.jobLeases[jobID]?.map(\.url.path) == [fixture.output.path])
        let uncreated = folder.appending(path: "Not Yet Created", directoryHint: .isDirectory)
        let granted = workspace.reconnectTransferGrant(fixture.output, covering: uncreated, jobID: jobID)
        #expect(granted.contains("Folder access updated"))
        let grants = workspace.access.authorizations(for: [fixture.output, folder, nested, uncreated])
        #expect(grants.map(\.url.path) == [fixture.output.path])
    }

    @Test(arguments: [TransferPurpose?.some(.ingest), .some(.copyPhotos), .some(.rename), nil])
    func reconnectCompletionRecordsAccessWhileAnotherWorkflowKeepsResumeLocked(_ setupPurpose: TransferPurpose?) async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("Pending.JPG")
        let preview = try await operations.previewIngest(groups: [IngestGroup(files: [photo])], primary: fixture.output)
        let job = try await operations.confirmIngest(preview)
        try #require(job.canReconnectTransferFolder(fixture.source))

        switch setupPurpose {
        case .ingest: workspace.beginIngest()
        case .copyPhotos, .rename:
            let purpose = try #require(setupPurpose)
            workspace.dialog = TransferDraft(purpose: purpose, prefix: "")
        case nil: workspace.exports.activity = .sending(UUID(), stopRequested: false)
        }
        let setup = workspace.dialog
        let export = workspace.exports.activity
        try #require(setup?.purpose == setupPurpose)
        try #require(workspace.exports.isWorking == (setupPurpose == nil))
        let deselected = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                    for: job, isSelected: { false })
        #expect(deselected == nil)
        #expect(workspace.jobLeases[job.id] == nil)
        let message = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                 for: job, isSelected: { true })

        #expect(message?.contains("Folder access updated") == true)
        #expect(message?.contains("after the other setup or job finishes") == true)
        #expect(workspace.jobLeases[job.id]?.map(\.url.path) == [fixture.source.path])
        let reopenedAccess = FolderAccess(defaults: fixture.defaults)
        #expect(try reopenedAccess.authorization(for: fixture.source).url.path == fixture.source.path)
        #expect(workspace.dialog === setup)
        #expect(workspace.exports.activity == export)
        #expect(!workspace.canResumeTransfers)
        workspace.resumeLoggedTransfer(job)
        #expect(workspace.transferTask == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        if let setup { workspace.cancelTransferDraft(setup, closeNativeWindow: false) }
        else { workspace.exports.activity = nil }
        #expect(workspace.canResumeTransfers)
    }

    @Test func logReadsOneCommittedIngestAndUsesGuardedResume() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let first = try fixture.photo("Done.JPG")
        let secondSource = fixture.root.appending(path: "Secondary Source", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: false)
        let second = secondSource.appending(path: "Pending.JPG")
        try Data("pending bytes".utf8).write(to: second)
        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [first], relativeDirectory: ["Done"]),
            IngestGroup(files: [second], relativeDirectory: ["Pending"])
        ], primary: fixture.output)
        let ingest = try await operations.confirmIngest(preview)
        let firstOutput = try #require(ingest.items.first?.destination)
        let secondOutput = try #require(ingest.items.last?.destination)
        // Leave the second capture pending after verifying the first one.
        let blocker = try FileOperations(journalURL: fixture.root.appending(path: "Support/Transfers.sqlite")) { item, checkpoint in
            guard item.source.lastPathComponent == second.lastPathComponent, case .beforePublish = checkpoint else { return }
            throw FileOperationError.changed(item.destination)
        }
        let interrupted = try await blocker.run(jobID: ingest.id)
        try #require(interrupted.completedCount == 1)

        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.openJobLog(jobID: ingest.id)
        let scope = workspace.jobLogRequest
        let unavailable = try await workspace.readTransferRecovery(jobID: UUID())
        #expect(unavailable == nil)
        let recovery = try #require(try await workspace.readTransferRecovery(jobID: ingest.id))
        #expect(recovery.job.id == ingest.id)
        #expect(recovery.canResume)
        #expect(!recovery.repeatCopy)
        #expect(recovery.primary.verified == 1 && recovery.primary.total == 2)
        #expect(recovery.unfinishedFiles.map(\.destination) == [secondOutput])
        #expect(Set(recovery.destinations.map(\.path)) == [
            firstOutput.deletingLastPathComponent().path, secondOutput.deletingLastPathComponent().path
        ])
        #expect(Set(recovery.reconnectFolders.map(\.path)) == [
            secondSource.resolvingSymlinksInPath().path, secondOutput.deletingLastPathComponent().path
        ])
        #expect(!recovery.job.canReconnectTransferFolder(firstOutput.deletingLastPathComponent()))
        #expect(recovery.job.canReconnectTransferFolder(secondOutput.deletingLastPathComponent()))
        #expect(!recovery.job.canReconnectTransferFolder(fixture.root))

        let grant = workspace.reconnectTransferGrant(fixture.output, covering: secondOutput.deletingLastPathComponent(),
                                                      jobID: recovery.job.id)
        #expect(grant.contains("Folder access updated"))
        #expect(workspace.jobLeases[recovery.job.id]?.map(\.url.path) == [fixture.output.path])

        var logMessage: String?
        workspace.metadataPending.insert("metadata in flight")
        workspace.resumeLoggedTransfer(recovery.job) { logMessage = $0 }
        #expect(logMessage?.contains("metadata saves") == true)
        #expect(workspace.transferTask == nil)

        workspace.metadataPending.removeAll()
        workspace.resumeLoggedTransfer(recovery.job) { logMessage = $0 }
        let transfer = try #require(workspace.transferTask)
        await transfer.value
        await workspace.historyTask?.value
        #expect(logMessage == nil)
        #expect(workspace.jobLogRequest == scope)
        #expect(try Data(contentsOf: secondOutput) == Data(contentsOf: second))
        let completed = try #require(try await workspace.readTransferRecovery(jobID: ingest.id))
        #expect(completed.job.isComplete)
        #expect(!completed.canResume)
        #expect(completed.reconnectFolders.isEmpty)
        workspace.resumeLoggedTransfer(recovery.job)
        #expect(workspace.transferTask == nil)
    }

    @Test func logOffersRepeatCopyWithoutResumeAndCanLoadRenameRecovery() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("Frame.JPG")
        let preview = try await operations.previewPhotoCopy(groups: [PhotoCopyGroup(files: [photo])],
                                                            destination: fixture.output, conflicts: .fail)
        let copy = try await operations.confirmPhotoCopy(preview, after: nil)
        let rename = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "Renamed_"))
        workspace.refreshHistory()
        await workspace.historyTask?.value

        let copyRecovery = try #require(try await workspace.readTransferRecovery(jobID: copy.id))
        #expect(copyRecovery.repeatCopy)
        #expect(!copyRecovery.canResume)
        #expect(copyRecovery.reconnectFolders.isEmpty)
        #expect(!copyRecovery.job.canReconnectTransferFolder(fixture.output.resolvingSymlinksInPath()))
        #expect(copyRecovery.destinations.map(\.path) == [fixture.output.resolvingSymlinksInPath().path])
        workspace.resumeLoggedTransfer(copyRecovery.job)
        #expect(workspace.transferTask == nil)

        let renameRecovery = try #require(try await workspace.readTransferRecovery(jobID: rename.id))
        #expect(renameRecovery.canResume)
        #expect(!renameRecovery.repeatCopy)
        #expect(renameRecovery.reconnectFolders.map(\.path) == [fixture.source.resolvingSymlinksInPath().path])
        #expect(renameRecovery.job.canReconnectTransferFolder(fixture.source.resolvingSymlinksInPath()))
    }

    @Test func closingLogCancelsItsReconnectPanel() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let log = NSWindow()
        workspace.jobLogWindow = log
        workspace.transferReconnectOwner = log
        let panel = NSOpenPanel()
        workspace.transferReconnectPanel = panel

        #expect(!workspace.canResumeTransfers)
        #expect(!workspace.permitsReviewInteraction(in: log))
        workspace.jobLogWindowDidClose()
        #expect(workspace.transferReconnectPanel == nil)
        #expect(workspace.transferReconnectOwner == nil)
        #expect(workspace.canResumeTransfers)
    }

    @MainActor private struct HistoryFixture {
        let root: URL
        let source: URL
        let output: URL
        let defaults: UserDefaults
        let defaultsDomain: String
        let workspace: Workspace

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            output = root.appending(path: "Output", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            defaultsDomain = "FrameReviewTransferHistoryTests.\(root.lastPathComponent)"
            defaults = try #require(UserDefaults(suiteName: defaultsDomain))
            workspace = Workspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
        }

        func photo(_ name: String) throws -> URL {
            let url = source.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }

        func remove() {
            defaults.removePersistentDomain(forName: defaultsDomain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
