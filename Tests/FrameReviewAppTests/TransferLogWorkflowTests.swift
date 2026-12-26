import AppKit
import FrameReviewCore
import SQLite3
import Testing
import os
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
        let second = try await operations.planRename(groups: [[fixture.photo("Second.JPG")]],
                                                    recipe: RenameRecipe(prefix: "Renamed_"))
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
        #expect(try await workspace.readTransferRecovery(jobID: second.id)?.job.id == second.id)
        #expect(workspace.transferTask == nil)
        #expect(workspace.jobLogRequest.jobID == complete.id)
        #expect(try await operations.job(id: second.id)?.completedCount == 0)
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

        let draft = IngestDraft()
        let run = try #require(workspace.startConfirmedTransfer(draft, job: plan))
        #expect(workspace.currentJobSummary == nil)
        await run.value
        await workspace.historyTask?.value

        let result = try #require(workspace.displayedJobStatus)
        #expect(result.id == plan.id)
        #expect(result.phase == .failed)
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
    func reconnectCompletionRecordsAccessWhileAnotherWorkflowIsActive(_ setupPurpose: TransferPurpose?) async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("Pending.JPG")
        let job = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "Renamed_"))
        try #require(workspace.reconnectFolders(for: .init(job)).contains(fixture.source))

        switch setupPurpose {
        case .ingest: workspace.beginIngest()
        case .copyPhotos: workspace.transferWorkflow.draft = CopyDraft()
        case .rename: workspace.transferWorkflow.draft = RenameDraft()
        case nil: workspace.exports.activity = .sending(UUID(), stopRequested: false)
        }
        let setup = workspace.dialog
        let export = workspace.exports.activity
        try #require(setup?.purpose == setupPurpose)
        try #require(workspace.exports.isWorking == (setupPurpose == nil))
        let deselected = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                    for: .init(job), isSelected: { false })
        #expect(deselected == nil)
        #expect(workspace.jobLeases[job.id] == nil)
        let message = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                 for: .init(job), isSelected: { true })

        #expect(message?.contains("Folder access updated") == true)
        #expect(message?.contains("remains stopped") == true)
        #expect(workspace.jobLeases[job.id]?.map(\.url.path) == [fixture.source.path])
        let reopenedAccess = FolderAccess(defaults: fixture.defaults)
        #expect(try reopenedAccess.authorization(for: fixture.source).url.path == fixture.source.path)
        #expect(workspace.dialog === setup)
        #expect(workspace.exports.activity == export)
        #expect(!workspace.canReconnectTransferFolders)
        #expect(workspace.transferTask == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        if let setup { workspace.cancelTransferDraft(setup, closeNativeWindow: false) }
        else { workspace.exports.activity = nil }
        #expect(workspace.canReconnectTransferFolders)
    }

    @Test(arguments: [false, true])
    func continueFinishesAStoppedJobInItsFolder(captioned: Bool) async throws {
        let names = captioned ? ["A.ARW", "B.ARW", "C.ARW"] : ["A.ARW", "A.JPG", "B.ARW", "C.ARW"]
        let fixture = try await stoppedFixture(names, captioned: captioned)
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        try #require(first.completedCount == 1 && !first.isComplete)
        let published = try #require(first.items.first { $0.status == .complete }).destination
        let identity = try FileManager.default.attributesOfItem(atPath: published.path)[.systemFileNumber] as? Int

        await (try #require(workspace.continueIngest(first.id))).value
        await workspace.transferTask?.value
        let second = try #require(workspace.currentJob)
        try #require(second.id != first.id && second.isComplete)
        #expect(second.items.filter(\.canUndoCopy).count == second.items.count - 1)
        #expect(!second.items.contains { $0.destination == published && $0.canUndoCopy })
        // The continuation keeps the stopped job's names, including its sequence numbers.
        #expect(Set(second.items.map(\.destination.path)) == Set(first.items.map(\.destination.path)))
        let folder = published.deletingLastPathComponent()
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
            == Set(first.items.map(\.destination.lastPathComponent)))
        #expect(try FileManager.default.attributesOfItem(atPath: published.path)[.systemFileNumber] as? Int == identity)

        let again = try await fixture.ingest(captioned: captioned)
        #expect(again.ingestPreview?.items.isEmpty == true)
        workspace.cancelTransferDraft(again, closeNativeWindow: false)

        // The stopped job no longer holds the folder, including after a relaunch.
        let fresh = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"))
        fresh.refreshHistory(recoveringBatches: true)
        await fresh.historyTask?.value
        let worker = try #require(fresh.operations)
        let renamed = folder.deletingLastPathComponent().appending(path: "Renamed", directoryHint: .isDirectory)
        try await worker.renameReviewFolder(folder, to: renamed,
                                            identity: try #require(FolderScanRootIdentity.identity(at: folder)))
    }

    @Test func continueRefusesToFinishOverAChangedFile() async throws {
        let fixture = try await stoppedFixture(["A.ARW", "A.JPG"])
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let published = try #require(first.items.first { $0.status == .complete }).destination
        try Data("other".utf8).write(to: published)

        await (try #require(workspace.continueIngest(first.id))).value
        #expect(workspace.currentJob?.id == first.id)
        #expect(workspace.transferWorkflow.stoppedIngest?.message?.contains(published.lastPathComponent) == true)
        #expect(try Data(contentsOf: published) == Data("other".utf8))
    }

    @Test(arguments: [true, false])
    func partialIngestKeepsItsEndingAndReleasesAccountedFolders(stopped: Bool) async throws {
        let fixture = try HistoryFixture { item, checkpoint in
            if stopped, item.source.lastPathComponent == "A.JPG", case .afterPublish = checkpoint {
                withUnsafeCurrentTask { $0?.cancel() }
            } else if !stopped, item.source.lastPathComponent == "B.JPG", case .beforePublish = checkpoint {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        defer { fixture.remove() }
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close) }
        for name in ["A.JPG", "B.JPG", "C.JPG"] { _ = try fixture.photo(name) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(fixture.output)
        draft.ingestOptions = IngestOptions(folderPattern: "Partial")
        workspace.addIngestFolders([FolderLease(fixture.source)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.previewTransfer(draft))).value
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        let job = try #require(workspace.currentJob)
        try #require(job.completedCount == 1)
        #expect(job.ingestEnding == (stopped ? .stopped : .failed))
        #expect(workspace.displayedJobStatus?.phase == (stopped ? .stopped : .failed))
        await workspace.jobLog.flush()
        let baseline = await workspace.jobLog.snapshot(matching: .init(jobID: job.id))
        #expect(baseline.entries.count { $0.step == (stopped ? "Stopped" : "Failed") } == 1)
        workspace.reviewActivity.acknowledge(workspace.reviewActivity.issues)
        for attempt in 1...2 {
            let fresh = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"))
            var alerts = 0
            fresh.reviewActivity.failureSound = { alerts += 1 }
            fresh.refreshHistory(recoveringBatches: true)
            await fresh.historyTask?.value
            let worker = try #require(fresh.operations)
            #expect(fresh.transferWorkflow.stoppedIngest?.id == (stopped ? job.id : nil))
            #expect(try await worker.job(id: job.id)?.ingestEnding == job.ingestEnding)
            #expect(try await worker.unfinishedJobs().isEmpty)
            let snapshot = await fresh.jobLog.snapshot(matching: .init(jobID: job.id))
            #expect(snapshot.entries.map(\.id) == baseline.entries.map(\.id))
            #expect(alerts == 0)
            if attempt == 2 {
                let folder = job.items[0].destination.deletingLastPathComponent()
                let renamed = folder.deletingLastPathComponent().appending(path: "Renamed", directoryHint: .isDirectory)
                let identity = try #require(FolderScanRootIdentity.identity(at: folder))
                try await worker.renameReviewFolder(folder, to: renamed, identity: identity)
                #expect(try FileManager.default.contentsOfDirectory(atPath: renamed.path) == ["A.JPG"])
            }
        }
    }

    @Test func failedIngestKeepsItsLogAndCanStartFreshFromTheOriginals() async throws {
        let fixture = try HistoryFixture(transferFault: { item, checkpoint in
            guard item.source.lastPathComponent == "Pending.JPG", item.destination.pathComponents.contains("First Run"),
                  case .beforePublish = checkpoint else { return }
            throw NSError(domain: "TransferLogWorkflowTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Simulated card removal before publication."
            ])
        })
        defer { fixture.remove() }
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close) }
        let operations = try #require(workspace.operations)
        let first = try fixture.photo("Done.JPG")
        let second = try fixture.photo("Pending.JPG")

        func ingest(into subfolder: String) async throws -> FileJob {
            workspace.beginIngest()
            let draft = try #require(workspace.ingestDraft)
            draft.primary = FolderLease(fixture.output)
            draft.ingestOptions = IngestOptions(folderPattern: subfolder)
            workspace.addIngestFolders([FolderLease(fixture.source)], to: draft)
            for scan in draft.ingestScans.values { await scan.value }
            await (try #require(workspace.previewTransfer(draft))).value
            await (try #require(workspace.commitTransfer(draft))).value
            await workspace.transferTask?.value
            await workspace.historyTask?.value
            return try #require(workspace.currentJob)
        }

        workspace.refreshHistory()
        await workspace.historyTask?.value
        let interrupted = try await ingest(into: "First Run")
        try #require(interrupted.completedCount == 1 && interrupted.failedCount == 1)
        let firstOutput = try #require(interrupted.items.first?.destination)
        let secondOutput = try #require(interrupted.items.last?.destination)
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.id == interrupted.id && failure.phase == .failed)
        #expect(failure.message?.contains("Simulated card removal") == true)
        #expect(failure.message?.contains("Start a new Ingest") == true)
        workspace.openJobLog(jobID: interrupted.id)
        let unavailable = try await workspace.readTransferRecovery(jobID: UUID())
        #expect(unavailable == nil)
        let recovery = try #require(try await workspace.readTransferRecovery(jobID: interrupted.id))
        #expect(recovery.primary.verified == 1 && recovery.primary.total == 2)
        #expect(recovery.unfinishedFiles.map(\.destination) == [secondOutput])
        #expect(recovery.unfinishedFiles.first?.error?.contains("Simulated card removal") == true)
        #expect(recovery.unfinishedFiles.first?.failure?.stage == .publishCopy)
        #expect(recovery.unfinishedFiles.first?.failure?.systemDomain == "TransferLogWorkflowTests")
        #expect(recovery.unfinishedFiles.first?.failure?.systemCode == 1)
        #expect(recovery.reconnectFolders.isEmpty)
        #expect(workspace.transferReservations?[interrupted.id] == nil)
        #expect(workspace.jobLeases[interrupted.id] == nil)
        #expect(workspace.transferTask == nil)

        let fresh = try await ingest(into: "Fresh Run")
        #expect(fresh.id != interrupted.id && fresh.isComplete && fresh.completedCount == 2)
        #expect(try await operations.job(id: interrupted.id)?.failedCount == 1)
        #expect(workspace.jobLogRequest.jobID == interrupted.id)
        #expect(try Data(contentsOf: first) == Data("Done.JPG".utf8))
        #expect(try Data(contentsOf: second) == Data("Pending.JPG".utf8))
        #expect(try Data(contentsOf: firstOutput) == Data(contentsOf: first))
        #expect(!FileManager.default.fileExists(atPath: secondOutput.path))
        for item in fresh.items { #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source)) }
        await workspace.jobLog.flush()
        let savedLog = await workspace.jobLog.snapshot(matching: .init(jobID: interrupted.id, errorsOnly: true))
        #expect(savedLog.entries.contains { $0.message.contains("Simulated card removal") })
        #expect(savedLog.entries.contains { $0.message.contains("Start a new Ingest from the original card or folder") })
        let detail = try #require(savedLog.entries.first { $0.context?.failure?.stage == .publishCopy })
        #expect(detail.context?.sourcePath == second.resolvingSymlinksInPath().path)
        #expect(detail.context?.role == .primary)
        #expect(savedLog.transferResults[interrupted.id]?.primary == .init(completed: 1, total: 2))
    }

    @Test func logLoadsCopyWithoutResumeAndCanLoadRenameRecovery() async throws {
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
        #expect(copyRecovery.reconnectFolders.isEmpty)
        #expect(!workspace.reconnectFolders(for: copyRecovery).contains(fixture.output.resolvingSymlinksInPath()))
        #expect(copyRecovery.destinations.map(\.path) == [fixture.output.resolvingSymlinksInPath().path])
        #expect(workspace.transferTask == nil)

        // Application delivery also excludes conflicting transfers, but it has
        // its own Activity. The last file job cannot inherit its Stop button.
        workspace.transferWorkflow.currentJob = copy
        workspace.exports.applicationMoveTask = Task<Void, Error> {}
        #expect(workspace.runningTransfer)
        #expect(workspace.activeTransferStatus == nil)
        #expect(!workspace.displayedJobStatuses.contains { $0.id == copy.id && $0.canStop })
        workspace.exports.applicationMoveTask = nil

        let renameRecovery = try #require(try await workspace.readTransferRecovery(jobID: rename.id))
        #expect(renameRecovery.reconnectFolders.map(\.path) == [fixture.source.resolvingSymlinksInPath().path])
        #expect(workspace.reconnectFolders(for: renameRecovery).contains(fixture.source.resolvingSymlinksInPath()))
    }

    @Test func closingLogCancelsItsReconnectPanel() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("Frame.JPG")
        let rename = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "Renamed_"))
        let log = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 240),
                           styleMask: [.titled], backing: .buffered, defer: false)
        log.isReleasedWhenClosed = false
        log.orderBack(nil)
        defer { log.close() }
        workspace.jobLogWindow = log
        let rawRequest = workspace.beginTransferReconnect(
            fixture.source, for: .init(rename), isSelected: { true }, report: { _ in }
        )
        let request = try #require(rawRequest)

        #expect(workspace.transferReconnectRequest?.id == request.id)
        #expect(!workspace.canReconnectTransferFolders)
        #expect(!workspace.permitsReviewInteraction(in: log))
        workspace.jobLogWindowDidClose()
        #expect(workspace.transferReconnectRequest == nil)
        #expect(workspace.canReconnectTransferFolders)
    }

    @Test func reconnectRequestBlocksConcurrencyAndIgnoresStaleCompletions() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let photo = try fixture.photo("Frame.JPG")
        let rename1 = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "First_"))
        let rename2 = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "Second_"))
        let log = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 240),
                           styleMask: [.titled], backing: .buffered, defer: false)
        log.isReleasedWhenClosed = false
        log.orderBack(nil)
        defer { log.close() }
        workspace.jobLogWindow = log
        defer { workspace.jobLogWindowDidClose() }

        var reports: [String] = []
        let firstRaw = workspace.beginTransferReconnect(
            fixture.source, for: .init(rename1), isSelected: { true }, report: { reports.append("first: \($0)") }
        )
        let first = try #require(firstRaw)
        // Concurrent reconnect attempt is blocked while an earlier request is active.
        let blocked = workspace.beginTransferReconnect(
            fixture.source, for: .init(rename2), isSelected: { true }, report: { reports.append("blocked: \($0)") }
        )
        #expect(blocked == nil)
        #expect(workspace.transferReconnectRequest?.id == first.id)

        // Cancel first request, start a new one, and deliver a stale completion for first: must be ignored.
        workspace.cancelTransferReconnect(first)
        #expect(workspace.transferReconnectRequest == nil)
        let activeRaw = workspace.beginTransferReconnect(
            fixture.source, for: .init(rename2), isSelected: { true }, report: { reports.append("active: \($0)") }
        )
        let active = try #require(activeRaw)
        workspace.finishTransferReconnect(first, result: .success([fixture.source]))
        #expect(workspace.transferReconnectRequest?.id == active.id)
        #expect(workspace.jobLeases[rename1.id] == nil)
        #expect(reports.isEmpty)

        // Valid active completion updates access grants and notifies the reporter.
        workspace.finishTransferReconnect(active, result: .success([fixture.source]))
        #expect(workspace.transferReconnectRequest == nil)
        #expect(reports.count == 1 && reports[0].hasPrefix("active: Folder access updated."))
        let resolvedSource = fixture.source.resolvingSymlinksInPath().path
        #expect(workspace.jobLeases[rename2.id]?.contains { $0.url.resolvingSymlinksInPath().path == resolvedSource } == true)
    }

    private func stoppedFixture(_ names: [String], after name: String? = nil, stops: Int = 1,
                                pattern: String = "{sequence}", captioned: Bool = false,
                                backup: URL? = nil) async throws -> HistoryFixture {
        let remaining = OSAllocatedUnfairLock(initialState: stops)
        let fixture = try HistoryFixture { item, checkpoint in
            guard case .afterPublish = checkpoint, name == nil || item.source.lastPathComponent == name else { return }
            if remaining.withLock({ count in
                guard count > 0 else { return false }
                count -= 1
                return true
            }) { withUnsafeCurrentTask { $0?.cancel() } }
        }
        for name in names { _ = try fixture.photo(name) }
        let workspace = fixture.workspace
        workspace.refreshHistory()
        await workspace.historyTask?.value
        let draft = try await fixture.ingest(captioned: captioned, pattern: pattern, backup: backup, start: true)
        try #require(workspace.currentJob?.ingestEnding == .stopped, Comment(rawValue: draft.error ?? "Expected Stop"))
        return fixture
    }

    @Test func continueAfterRelaunchKeepsOriginalCaptionAndCounterAndIgnoresNewPhotos() async throws {
        let fixture = try await stoppedFixture(["A.ARW", "B.ARW"], captioned: true)
        defer { fixture.remove() }
        let first = try #require(fixture.workspace.currentJob)
        let sidecar = try #require(first.items.first { $0.destination.pathExtension == "xmp" }?.destination)
        fixture.workspace.tabs.forEach(fixture.workspace.close)
        _ = try fixture.photo("New.JPG")
        let workspace = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"),
                                      folderAccess: FolderAccess(defaults: fixture.defaults))
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.refreshHistory(recoveringBatches: true)
        await workspace.historyTask?.value
        #expect(workspace.transferWorkflow.stoppedIngest?.id == first.id)
        #expect(workspace.transferTask == nil)
        #expect(TransferRecoverySnapshot(first).reconnectFolders.contains(fixture.source))
        let message = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                  for: .init(first), isSelected: { true })
        #expect(message?.contains("Activity") == true)
        #expect(workspace.transferTask == nil)
        let counter = workspace.saved.ingestOptions?.sequenceStart
        await (try #require(workspace.continueIngest(first.id))).value
        await workspace.transferTask?.value
        let second = try #require(workspace.currentJob)
        try #require(second.isComplete)
        #expect(second.items.map(\.destination) == first.items.map(\.destination))
        #expect(try await workspace.metadata.read(sidecar).metadata.caption == "Frame 0001")
        #expect(workspace.saved.ingestOptions?.sequenceStart == counter)
        #expect(workspace.transferWorkflow.stoppedIngest == nil)
        #expect(workspace.continueIngest(first.id) == nil)
    }

    @Test func supersededIngestCannotReconnectFromAnEarlierLogSelection() async throws {
        let fixture = try await stoppedFixture(["A.JPG", "B.JPG"])
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        await workspace.historyTask?.value
        let first = try #require(workspace.currentJob)
        let recovery = TransferRecoverySnapshot(first)
        var reports: [String] = []
        let proposed = workspace.beginTransferReconnect(
            fixture.source, for: recovery, isSelected: { true }, report: { reports.append($0) }
        )
        let request = try #require(proposed)
        // Accepting a newer Ingest retires Continue even if Log stays on the older job.
        workspace.transferWorkflow.stoppedIngest = nil
        workspace.jobLeases.removeValue(forKey: first.id)
        #expect(workspace.reconnectFolders(for: recovery).isEmpty)
        workspace.finishTransferReconnect(request, result: .success([fixture.source]))
        #expect(reports.isEmpty)
        #expect(workspace.jobLeases[first.id] == nil)
        let stale = workspace.beginTransferReconnect(
            fixture.source, for: recovery, isSelected: { true }, report: { _ in }
        )
        #expect(stale == nil)
    }

    @Test func repeatedStopsAndUndoKeepEarlierAttemptsFiles() async throws {
        let fixture = try await stoppedFixture(["A.JPG", "B.JPG", "C.JPG"], stops: 2)
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        await (try #require(workspace.continueIngest(first.id))).value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let second = try #require(workspace.currentJob)
        try #require(second.id != first.id && second.ingestEnding == .stopped)
        #expect(workspace.continueIngest(first.id) == nil)
        await (try #require(workspace.continueIngest(second.id))).value
        await workspace.transferTask?.value
        let third = try #require(workspace.currentJob)
        try #require(third.isComplete && third.items.filter(\.canUndoCopy).count == 1)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        for item in third.items {
            #expect(FileManager.default.fileExists(atPath: item.destination.path) == !item.canUndoCopy)
            #expect(try Data(contentsOf: item.source) == Data(item.source.lastPathComponent.utf8))
        }
    }

    @Test(arguments: [false, true])
    func continueChecksEarlierCompleteCapturesIncludingTheirSources(changeSource: Bool) async throws {
        let fixture = try await stoppedFixture(["A.JPG", "B.ARW", "B.JPG"])
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let item = try #require(first.items.first { $0.status == .complete })
        try #require(item.source.lastPathComponent == "A.JPG")
        try FileManager.default.removeItem(at: item.destination)
        if changeSource { try Data("new".utf8).write(to: item.source, options: .atomic) }
        await (try #require(workspace.continueIngest(first.id))).value
        await workspace.transferTask?.value
        if changeSource {
            #expect(workspace.currentJob?.id == first.id)
            #expect(workspace.transferWorkflow.stoppedIngest?.message != nil)
            #expect(first.items.allSatisfy { !FileManager.default.fileExists(atPath: $0.destination.path) })
        } else {
            #expect(workspace.currentJob?.isComplete == true)
            #expect(try Data(contentsOf: item.destination) == Data("A.JPG".utf8))
        }
    }

    @Test(arguments: ["Frame", "{sequence}"])
    func newIncrementalReservesUniqueNamesAndRetiresContinueOnlyOnStart(pattern: String) async throws {
        let fixture = try await stoppedFixture(["A.JPG", "B.JPG"], pattern: pattern)
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let worker = try #require(workspace.operations)
        let stale = try await worker.prepareIngestContinuation(first)
        _ = try fixture.photo("C.JPG")
        let draft = try await fixture.ingest(pattern: pattern)
        let preview = try #require(draft.ingestPreview)
        #expect(preview.skippedCaptureCount == 1)
        #expect(Set(preview.items.map(\.destination)).count == 2)
        workspace.cancelTransferDraft(draft, closeNativeWindow: false)
        #expect(workspace.canContinueIngest)
        _ = try await fixture.ingest(pattern: pattern, start: true)
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.transferWorkflow.stoppedIngest == nil)
        #expect(try await worker.stoppedIngest() == nil)
        await #expect(throws: FileOperationError.self) { try await worker.confirmIngest(stale) }
    }

    @Test(arguments: [false, true])
    func newIncrementalUsesExactMatchesOrRenamesTheWholePair(conflict: Bool) async throws {
        let fixture = try await stoppedFixture(["A.ARW", "A.JPG"], pattern: "Photo")
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let original = try #require(first.items.first { $0.status == .complete }?.destination)
        if conflict { try Data("different".utf8).write(to: original, options: .atomic) }
        let before = try Data(contentsOf: original)
        _ = try await fixture.ingest(pattern: "Photo", start: true)
        let next = try #require(workspace.currentJob)
        try #require(next.id != first.id && next.isComplete)
        let stem = conflict ? "Photo_2" : "Photo"
        #expect(Set(next.items.map(\.destination.lastPathComponent)) == [stem + ".ARW", stem + ".JPG"])
        #expect(next.items.filter(\.canUndoCopy).count == (conflict ? 2 : 1))
        #expect(try Data(contentsOf: original) == before)
        let worker = try #require(workspace.operations)
        #expect(try await worker.unfinishedJobs().contains { $0.id == first.id } == conflict)
    }

    @Test func anotherCardWithTheSameNamesCannotResolveASplitCapture() async throws {
        let fixture = try await stoppedFixture(["A.ARW", "A.JPG"])
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let worker = try #require(workspace.operations)
        let other = fixture.root.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        for item in first.items { try FileManager.default.copyItem(at: item.source, to: other.appending(path: item.source.lastPathComponent)) }
        _ = try await fixture.ingest(card: other, start: true)
        let second = try #require(workspace.currentJob)
        try #require(second.isComplete && second.items.map(\.destination) == first.items.map(\.destination))
        #expect(try await worker.unfinishedJobs().contains { $0.id == first.id })
    }

    @Test func changedReviewedFileBlocksConfirmationBeforeEarlierWrites() async throws {
        let fixture = try await stoppedFixture(["B.ARW", "B.JPG"], pattern: "{original}")
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        _ = try fixture.photo("A.JPG")
        let planned = try await fixture.ingest(pattern: "{original}")
        let earlier = try #require(planned.ingestPreview?.items.first { $0.source.lastPathComponent == "A.JPG" }?.destination)
        let old = try #require(first.items.first { $0.status == .complete }?.destination)
        try Data("other".utf8).write(to: old, options: .atomic)
        await workspace.commitTransfer(planned)?.value
        await workspace.transferTask?.value
        #expect(!FileManager.default.fileExists(atPath: earlier.path))
        #expect(workspace.currentJob?.id == first.id)
        #expect(workspace.transferWorkflow.stoppedIngest?.id == first.id)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil),
          arguments: ["missing file", "wrong file", "missing folder", "replacement folder"])
    func continueRequiresOriginalBackupAndVerifiesEarlierPairs(change: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let backup = URL(filePath: path, directoryHint: .isDirectory).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: backup) }
        let fixture = try await stoppedFixture(["A.JPG", "B.ARW", "B.JPG"], after: "B.ARW", backup: backup)
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close); fixture.remove() }
        let first = try #require(workspace.currentJob)
        let old = try #require(first.items.first { $0.role == .backup && $0.status == .complete }?.destination)
        let folder = old.deletingLastPathComponent()
        switch change {
        case "missing file": try FileManager.default.removeItem(at: old)
        case "wrong file": try Data("WRONG".utf8).write(to: old, options: .atomic)
        default:
            try FileManager.default.moveItem(at: folder, to: backup.appending(path: "Held"))
            if change == "replacement folder" { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        }
        await (try #require(workspace.continueIngest(first.id))).value
        await workspace.transferTask?.value
        if change == "missing file" {
            #expect(workspace.currentJob?.isComplete == true)
            #expect(try Data(contentsOf: old) == Data("A.JPG".utf8))
            #expect(workspace.currentJob?.items.map(\.destination) == first.items.map(\.destination))
        } else {
            #expect(workspace.currentJob?.id == first.id)
            #expect(workspace.transferWorkflow.stoppedIngest?.message != nil)
            #expect(first.items.filter { $0.status != .complete }.allSatisfy { !FileManager.default.fileExists(atPath: $0.destination.path) })
            if change == "wrong file" { #expect(try Data(contentsOf: old) == Data("WRONG".utf8)) }
        }
    }

    @MainActor private struct HistoryFixture {
        let root: URL
        let source: URL
        let output: URL
        let defaults: UserDefaults
        let defaultsDomain: String
        let workspace: Workspace

        init(transferFault: @escaping FileOperations.FaultInjection = { _, _ in }) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            output = root.appending(path: "Output", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            defaultsDomain = "FrameReviewTransferHistoryTests.\(root.lastPathComponent)"
            defaults = try #require(UserDefaults(suiteName: defaultsDomain))
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), transferFault: transferFault,
                                  folderAccess: FolderAccess(defaults: defaults))
        }

        func photo(_ name: String) throws -> URL {
            let url = source.appending(path: name)
            try Data(name.utf8).write(to: url)
            return url
        }

        func ingest(captioned: Bool = false, pattern: String = "{sequence}", card: URL? = nil,
                    backup: URL? = nil, start: Bool = false) async throws -> IngestDraft {
            workspace.beginIngest()
            let draft = try #require(workspace.ingestDraft)
            draft.primary = FolderLease(output)
            draft.backup = backup.map { FolderLease($0) }
            var options = IngestOptions(folderPattern: "Job", filenamePattern: pattern)
            options.incremental = true
            if captioned { options.metadata.editTemplateText("Frame {sequence}", for: .caption) }
            draft.ingestOptions = options
            workspace.addIngestFolders([FolderLease(card ?? source)], to: draft)
            for scan in draft.ingestScans.values { await scan.value }
            if start {
                await (try #require(workspace.startIngest(draft))).value
                await workspace.transferTask?.value
                await workspace.historyTask?.value
            } else {
                await workspace.previewTransfer(draft)?.value
            }
            return draft
        }

        func remove() {
            defaults.removePersistentDomain(forName: defaultsDomain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
