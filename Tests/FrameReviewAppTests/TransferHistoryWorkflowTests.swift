import AppKit
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct TransferHistoryWorkflowTests {
    @Test func selectingOldResultsDoesNotBlockReviewOrFollowAnUnrelatedNewTransfer() async throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let operations = try #require(workspace.operations)
        let complete = try await operations.planCopy(groups: [[fixture.photo("Completed.JPG")]], primary: fixture.output)
        _ = try await operations.run(jobID: complete.id)
        let first = try await operations.planCopy(groups: [[fixture.photo("First.JPG")]], primary: fixture.output)
        let second = try await operations.planCopy(groups: [[fixture.photo("Second.JPG")]], primary: fixture.output)
        workspace.refreshHistory()
        await workspace.historyTask?.value
        #expect(workspace.historySummaries.isEmpty)
        #expect(workspace.unfinishedTransferJobs.map(\.id) == [second.id, first.id])

        let reviewWindow = NSWindow()
        let historyWindow = NSWindow()
        workspace.historyWindow = historyWindow
        workspace.presentHistoryWindow = { workspace.historyWindowDidAppear() }
        defer {
            workspace.presentHistoryWindow = nil
            workspace.historyWindowDidClose()
        }
        workspace.showHistory()
        await workspace.historyIndexTask?.value
        workspace.selectHistoryJob(first.id)
        workspace.selectHistoryJob(complete.id)
        await workspace.historyDetailTask?.value
        #expect(workspace.historyDetail?.id == complete.id)
        #expect(workspace.historyDetail?.isComplete == true)
        #expect(workspace.permitsReviewInteraction(in: reviewWindow))
        #expect(!workspace.permitsReviewInteraction(in: historyWindow))
        workspace.updateHistoryKeyWindow(historyWindow)
        #expect(workspace.historyWindowIsKey)
        workspace.updateHistoryKeyWindow(reviewWindow)
        #expect(!workspace.historyWindowIsKey)

        workspace.selectHistoryJob(first.id)
        await workspace.historyDetailTask?.value
        workspace.metadataPending.insert("metadata in flight")
        workspace.retry(first)
        #expect(workspace.historyActionMessage?.contains("metadata saves") == true)
        #expect(workspace.transferTask == nil)
        workspace.metadataPending.removeAll()
        workspace.retry(first)
        let firstRun = try #require(workspace.transferTask)
        await firstRun.value
        await workspace.historyTask?.value
        #expect(workspace.historyDetail?.isComplete == true)
        #expect(workspace.historyActionMessage == nil)

        workspace.retry(second)
        let secondRun = try #require(workspace.transferTask)
        #expect(workspace.currentJob?.id == second.id)
        #expect(workspace.historyDetailID == first.id)
        #expect(workspace.historyDetail?.isComplete == true)
        workspace.showCurrentTransfer()
        #expect(workspace.historyDetailID == second.id)
        #expect(workspace.historyDetail?.id == second.id)
        workspace.selectHistoryJob(first.id)
        await workspace.historyDetailTask?.value
        await secondRun.value
        await workspace.historyTask?.value
        await workspace.historyIndexTask?.value
        #expect(workspace.historyDetail?.id == first.id)
        #expect(workspace.historySummaries.filter { !$0.isComplete }.isEmpty)
        workspace.historyWindowDidClose()
        #expect(workspace.historyDetail == nil)
    }

    @Test func reconnectChecksTheRecordedFolderAndSharesTheGrantAcrossNestedDestinations() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let jobID = UUID()
        let folder = fixture.output.appending(path: "20261126_Test", directoryHint: .isDirectory)
        let nested = folder.appending(path: "Camera 1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)

        workspace.reconnectHistoryGrant(fixture.source, covering: folder, jobID: jobID)
        #expect(workspace.jobLeases[jobID] == nil)
        #expect(workspace.historyActionMessage?.contains(folder.lastPathComponent) == true)
        #expect(throws: FolderAccessError.self) { try workspace.access.authorization(for: fixture.source) }

        workspace.reconnectHistoryGrant(fixture.output, covering: folder, jobID: jobID)
        #expect(workspace.jobLeases[jobID]?.map(\.url.path) == [fixture.output.path])
        let uncreated = folder.appending(path: "Not Yet Created", directoryHint: .isDirectory)
        workspace.reconnectHistoryGrant(fixture.output, covering: uncreated, jobID: jobID)
        #expect(workspace.historyActionMessage?.contains("Folder access updated") == true)
        let grants = workspace.access.authorizations(for: [fixture.output, folder, nested, uncreated])
        #expect(grants.map(\.url.path) == [fixture.output.path])
    }

    @Test func logReadsOneCommittedIngestAndUsesGuardedResumeWithoutChangingHistorySelection() async throws {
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
        workspace.selectHistoryJob(UUID())
        let historySelection = workspace.historyDetailID
        let unavailable = try await workspace.readTransferRecovery(jobID: UUID())
        #expect(unavailable == nil)
        let recovery = try #require(try await workspace.readTransferRecovery(jobID: ingest.id))
        #expect(recovery.job.id == ingest.id)
        #expect(recovery.canResume)
        #expect(!recovery.repeatCopy)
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
        #expect(workspace.historyActionMessage == nil)

        var logMessage: String?
        workspace.metadataPending.insert("metadata in flight")
        workspace.resumeLoggedTransfer(recovery.job) { logMessage = $0 }
        #expect(logMessage?.contains("metadata saves") == true)
        #expect(workspace.historyActionMessage == nil)
        #expect(workspace.transferTask == nil)

        workspace.metadataPending.removeAll()
        workspace.resumeLoggedTransfer(recovery.job) { logMessage = $0 }
        let transfer = try #require(workspace.transferTask)
        await transfer.value
        await workspace.historyTask?.value
        #expect(logMessage == nil)
        #expect(workspace.historyDetailID == historySelection)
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

    @Test func closingTransferHistoryLeavesAReconnectOwnedByLog() throws {
        let fixture = try HistoryFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let history = NSWindow()
        let log = NSWindow()
        workspace.historyWindow = history
        workspace.jobLogWindow = log
        workspace.transferReconnectOwner = log
        let panel = NSOpenPanel()
        workspace.transferReconnectPanel = panel

        #expect(!workspace.canResumeTransfers)
        #expect(!workspace.permitsReviewInteraction(in: log))
        workspace.historyWindowDidClose()
        #expect(workspace.transferReconnectPanel === panel)
        #expect(workspace.transferReconnectOwner === log)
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
