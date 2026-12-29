import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct WorkspaceStateRecoveryTests {
    @Test func rapidTagsPersistTogetherAndLeaveTheLastCompletedBackup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: "earlier")
        await save(workspace)

        for index in 0..<64 {
            workspace.marksStore.setLocalMark(LocalMark(picked: true), for: "frame-\(index)")
            workspace.saveWorkspace()
        }
        let flush = try #require(workspace.flushPendingSaves())
        #expect(await flush.value)
        #expect(try fixture.readWorkspace(at: fixture.workspace.url).marks == workspace.marksStore.localSnapshot)
        #expect(try fixture.readWorkspace(at: fixture.workspace.backupURL).marks == ["earlier": LocalMark(picked: true)])
    }

    @Test func firstRunIsQuietAndSavesMaintainAValidatedSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = testWorkspace(supportDirectory: fixture.root)
        #expect(workspace.workspaceRecoveryNotices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.workspace.url.path))

        workspace.saved.renamePrefix = "First_"
        await save(workspace)
        #expect(try fixture.readWorkspace(at: fixture.workspace.backupURL).renamePrefix == "First_")

        workspace.saved.renamePrefix = "Later_"
        await save(workspace)
        #expect(try fixture.readWorkspace(at: fixture.workspace.url).renamePrefix == "Later_")
        #expect(try fixture.readWorkspace(at: fixture.workspace.backupURL).renamePrefix == "First_")
        #expect(testWorkspace(supportDirectory: fixture.root).workspaceRecoveryNotices.isEmpty)
    }

    @Test(arguments: [true, false])
    func restoresAValidatedSnapshot(primaryIsCorrupt: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let initial = testWorkspace(supportDirectory: fixture.root)
        initial.marksStore.setLocalMark(LocalMark(picked: true), for: "keep")
        await save(initial)
        let corrupt = Data("{ unfinished workspace".utf8)
        if primaryIsCorrupt {
            try corrupt.write(to: fixture.workspace.url, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: fixture.workspace.url)
        }

        let restored = testWorkspace(supportDirectory: fixture.root)
        let notice = try #require(restored.workspaceRecoveryNotices.first)
        #expect(notice.title == "Restored workspace state")
        #expect(restored.reviewWarning(in: .contactSheet)?.text == notice.title)
        #expect(!notice.blocksSaving)
        #expect(restored.marksStore.localSnapshot["keep"]?.picked == true)
        if primaryIsCorrupt {
            #expect(notice.fileURL.lastPathComponent.hasPrefix("Workspace.recovery-"))
            #expect(try Data(contentsOf: notice.fileURL) == corrupt)
            #expect(notice.message.contains(notice.fileURL.path))
        } else {
            #expect(notice.fileURL == fixture.workspace.backupURL)
        }
        restored.dismissWorkspaceRecoveryNotice(notice.id)
        #expect(restored.workspaceRecoveryNotices.isEmpty)
        #expect(restored.reviewWarning(in: .contactSheet) == nil)

        let reopened = testWorkspace(supportDirectory: fixture.root)
        #expect(reopened.workspaceRecoveryNotices.isEmpty)
        #expect(reopened.marksStore.localSnapshot["keep"]?.picked == true)
    }

    @Test func corruptFilesStartFreshAndPreserveOriginalsIndependently() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspaceBytes = Data("invalid workspace".utf8)
        let sessionBytes = Data("invalid sessions".utf8)
        try workspaceBytes.write(to: fixture.workspace.url)
        try sessionBytes.write(to: fixture.sessions.url)
        try Data("invalid backup".utf8).write(to: fixture.sessions.backupURL)

        let workspace = testWorkspace(supportDirectory: fixture.root)
        #expect(workspace.workspaceRecoveryNotices.count == 2)
        for (notice, original) in zip(workspace.workspaceRecoveryNotices, [workspaceBytes, sessionBytes]) {
            #expect(!notice.blocksSaving)
            #expect(try Data(contentsOf: notice.fileURL) == original)
        }
        #expect(try fixture.readWorkspace(at: fixture.workspace.url).marks.isEmpty)
        #expect(try JSONDecoder().decode([SavedReviewSession].self, from: Data(contentsOf: fixture.sessions.url)).isEmpty)
        workspace.saved.renamePrefix = "New_"
        await save(workspace)
        #expect(try fixture.readWorkspace(at: fixture.workspace.url).renamePrefix == "New_")
        #expect(try Data(contentsOf: workspace.workspaceRecoveryNotices[0].fileURL) == workspaceBytes)
    }

    @Test func restoreFolderReviewSessionsFromTheirOwnSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = fixture.root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = testWorkspace(supportDirectory: fixture.root)
        let tab = ReviewTab(lease: FolderLease(folder))
        tab.enabledRatings = Set(3...5)
        first.folderTabs.append(tab)
        await first.flushReviewSessions()?.value
        let corrupt = Data("[ incomplete sessions".utf8)
        try corrupt.write(to: fixture.sessions.url, options: .atomic)

        let restored = testWorkspace(supportDirectory: fixture.root)
        let notice = try #require(restored.workspaceRecoveryNotices.first)
        #expect(notice.title == "Restored folder review sessions")
        #expect(try Data(contentsOf: notice.fileURL) == corrupt)
        let sessions = try JSONDecoder().decode([SavedReviewSession].self, from: Data(contentsOf: fixture.sessions.url))
        #expect(sessions.first?.folderPath == folder.path)
        #expect(sessions.first?.enabledRatings == Set(3...5))
    }

    @Test func failedPreservationProtectsTheOriginalEvenFromSubsequentSaves() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = Data("{ unfinished workspace".utf8)
        try original.write(to: fixture.workspace.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.root.path)
        let workspace = testWorkspace(supportDirectory: fixture.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.root.path)

        let notice = try #require(workspace.workspaceRecoveryNotices.first)
        #expect(notice.blocksSaving)
        #expect(notice.fileURL == fixture.workspace.url)
        #expect(notice.message.contains(fixture.workspace.url.path))
        workspace.dismissWorkspaceRecoveryNotice(notice.id)
        #expect(workspace.workspaceRecoveryNotices.count == 1)
        workspace.saved.renamePrefix = "Do not publish"
        await save(workspace)
        let keptOpen = workspace.prepareToQuit { prompt in
            guard case .unsavedReviewState(let reason) = prompt else {
                Issue.record("Expected a workspace warning")
                return false
            }
            #expect(reason.contains("Saving workspace state is paused"))
            return false
        }
        #expect(!(await keptOpen.value))
        let confirmed = workspace.prepareToQuit { prompt in
            if case .unsavedReviewState = prompt { return true }
            return false
        }
        #expect(await confirmed.value)
        #expect(try Data(contentsOf: fixture.workspace.url) == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.workspace.backupURL.path))
    }

    @Test func aDirectoryAtTheStatePathIsAReadFailureAndStaysInPlace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.workspace.url, withIntermediateDirectories: false)
        let original = fixture.workspace.url.appending(path: "Owner data")
        try Data([1]).write(to: original)
        let workspace = testWorkspace(supportDirectory: fixture.root)
        let notice = try #require(workspace.workspaceRecoveryNotices.first)
        #expect(notice.blocksSaving)
        #expect(notice.fileURL.path == fixture.workspace.url.path)
        await save(workspace)
        #expect(try Data(contentsOf: original) == Data([1]))
    }

    @Test func anUnreadablePrimaryIsPreservedWhenAValidBackupExists() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let initial = testWorkspace(supportDirectory: fixture.root)
        initial.saved.renamePrefix = "Backup_"
        await save(initial)
        initial.saved.renamePrefix = "Primary_"
        await save(initial)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.workspace.url.path)
        let workspace = testWorkspace(supportDirectory: fixture.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.workspace.url.path)

        let notice = try #require(workspace.workspaceRecoveryNotices.first)
        #expect(notice.blocksSaving)
        #expect(notice.fileURL == fixture.workspace.url)
        #expect(workspace.saved.renamePrefix.isEmpty)
        #expect(try fixture.readWorkspace(at: fixture.workspace.url).renamePrefix == "Primary_")
        #expect(try fixture.readWorkspace(at: fixture.workspace.backupURL).renamePrefix == "Backup_")
    }

    private func save(_ workspace: Workspace) async {
        workspace.saveWorkspace()
        await workspace.writeTask?.value
    }

    private struct Fixture {
        let root: URL
        let workspace: WorkspaceStateFile
        let sessions: WorkspaceStateFile

        init() throws {
            root = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            workspace = WorkspaceStateFile(url: root.appending(path: "Workspace.json"), name: "workspace state")
            sessions = WorkspaceStateFile(url: root.appending(path: "ReviewSessions.json"), name: "folder review sessions")
        }

        func readWorkspace(at url: URL) throws -> SavedWorkspace {
            try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: url))
        }

        func remove() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
