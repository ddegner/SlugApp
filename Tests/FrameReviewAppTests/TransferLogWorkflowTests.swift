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
        try #require(job.canReconnectTransferFolder(fixture.source))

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
                                                                    for: job, isSelected: { false })
        #expect(deselected == nil)
        #expect(workspace.jobLeases[job.id] == nil)
        let message = workspace.recordTransferReconnectSelection(fixture.source, covering: fixture.source,
                                                                 for: job, isSelected: { true })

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
    func incrementalIngestFinishesAStoppedJobInItsFolder(captioned: Bool) async throws {
        let stops = OSAllocatedUnfairLock(initialState: true)
        let fixture = try HistoryFixture { _, checkpoint in
            // Stop after the first file, partway through the first capture.
            if case .afterPublish = checkpoint, stops.withLock({ $0 }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        defer { fixture.remove() }
        let workspace = fixture.workspace
        defer { workspace.tabs.forEach(workspace.close) }
        for name in ["A.ARW", "A.JPG", "B.ARW", "C.ARW"] { _ = try fixture.photo(name) }
        if captioned { try FileManager.default.removeItem(at: fixture.source.appending(path: "A.JPG")) }
        workspace.refreshHistory()
        await workspace.historyTask?.value

        let stopped = try await fixture.ingest(captioned: captioned)
        await workspace.commitTransfer(stopped)?.value
        await workspace.transferTask?.value
        let first = try #require(workspace.currentJob)
        try #require(first.completedCount == 1 && !first.isComplete)
        let published = try #require(first.items.first { $0.status == .complete }).destination
        let identity = try FileManager.default.attributesOfItem(atPath: published.path)[.systemFileNumber] as? Int
        stops.withLock { $0 = false }

        let resumed = try await fixture.ingest(captioned: captioned)
        try #require(resumed.error == nil)
        await workspace.commitTransfer(resumed)?.value
        await workspace.transferTask?.value
        let second = try #require(workspace.currentJob)
        try #require(second.id != first.id && second.isComplete)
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

    @Test func incrementalIngestRefusesToFinishOverAChangedFile() async throws {
        let stops = OSAllocatedUnfairLock(initialState: true)
        let fixture = try HistoryFixture { _, checkpoint in
            if case .afterPublish = checkpoint, stops.withLock({ $0 }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        defer { fixture.remove() }
        let workspace = fixture.workspace
        for name in ["A.ARW", "A.JPG"] { _ = try fixture.photo(name) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        let stopped = try await fixture.ingest()
        await workspace.commitTransfer(stopped)?.value
        await workspace.transferTask?.value
        let first = try #require(workspace.currentJob)
        let published = try #require(first.items.first { $0.status == .complete }).destination
        try Data("other".utf8).write(to: published)
        stops.withLock { $0 = false }

        let resumed = try await fixture.ingest()
        #expect(resumed.ingestPreview == nil)
        #expect(resumed.error?.contains(published.lastPathComponent) == true)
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
        #expect(!copyRecovery.job.canReconnectTransferFolder(fixture.output.resolvingSymlinksInPath()))
        #expect(copyRecovery.destinations.map(\.path) == [fixture.output.resolvingSymlinksInPath().path])
        #expect(workspace.transferTask == nil)

        let renameRecovery = try #require(try await workspace.readTransferRecovery(jobID: rename.id))
        #expect(renameRecovery.reconnectFolders.map(\.path) == [fixture.source.resolvingSymlinksInPath().path])
        #expect(renameRecovery.job.canReconnectTransferFolder(fixture.source.resolvingSymlinksInPath()))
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
            fixture.source, for: rename, isSelected: { true }, report: { _ in }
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
            fixture.source, for: rename1, isSelected: { true }, report: { reports.append("first: \($0)") }
        )
        let first = try #require(firstRaw)
        // Concurrent reconnect attempt is blocked while an earlier request is active.
        let blocked = workspace.beginTransferReconnect(
            fixture.source, for: rename2, isSelected: { true }, report: { reports.append("blocked: \($0)") }
        )
        #expect(blocked == nil)
        #expect(workspace.transferReconnectRequest?.id == first.id)

        // Cancel first request, start a new one, and deliver a stale completion for first: must be ignored.
        workspace.cancelTransferReconnect(first)
        #expect(workspace.transferReconnectRequest == nil)
        let activeRaw = workspace.beginTransferReconnect(
            fixture.source, for: rename2, isSelected: { true }, report: { reports.append("active: \($0)") }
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

        /// Open Ingest into the same folder with the same names, and wait for its preview.
        func ingest(captioned: Bool = false) async throws -> IngestDraft {
            workspace.beginIngest()
            let draft = try #require(workspace.ingestDraft)
            draft.primary = FolderLease(output)
            var options = IngestOptions(folderPattern: "Job", filenamePattern: "{sequence}")
            options.incremental = true
            if captioned { options.metadata.editTemplateText("A caption", for: .caption) }
            draft.ingestOptions = options
            workspace.addIngestFolders([FolderLease(source)], to: draft)
            for scan in draft.ingestScans.values { await scan.value }
            await workspace.previewTransfer(draft)?.value
            return draft
        }

        func remove() {
            defaults.removePersistentDomain(forName: defaultsDomain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
