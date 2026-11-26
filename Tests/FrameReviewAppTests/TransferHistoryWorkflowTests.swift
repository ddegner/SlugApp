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
