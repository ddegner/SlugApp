import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @discardableResult
    private func makeFolder(_ name: String, in root: URL) throws -> URL {
        let child = root.appendingPathComponent(name)
        let fm = FileManager.default
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try fm.copyItem(at: root.appendingPathComponent("A0.jpg"), to: child.appendingPathComponent("One.jpg"))
        return child
    }

    @Test func folderOnServerRenameKeepsTheOpenSheetAndSelectionAcrossUndoAndRedo() async throws {
        try await fixture { root, workspace, session, server in
            try makeFolder("Work/Day", in: root)
            server.open(["Work", "Day"])
            try await eventually { !server.loading }
            let tab = server.tab
            let key = try #require(tab.visible.first?.id)
            tab.selection = [key]
            tab.inspect(key, in: .grid)
            let rename = workspace.reviewCommandAction(.renameFolder, surfaceMode: .grid)
            #expect(rename.isEnabled)
            rename.perform()
            let prompt = try #require(workspace.serverFolderPrompt)
            #expect(prompt.source == ["Work", "Day"])
            prompt.rename("Final")
            try await eventually { !server.busy }
            #expect(server.connected && server.tab === tab && server.path == ["Work", "Final"])
            #expect(tab.lease.url.lastPathComponent == "Final" && tab.selection == [key])
            #expect(tab.byID[key]?.primary.url.absoluteString.contains("/Final/") == true)
            #expect(server.historyStore.next(.undo)?.name == "Rename Folder")
            rename.perform()
            #expect(workspace.serverFolderPrompt == nil)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(server.path == ["Work", "Day"] && server.redo.count == 1)
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(server.path == ["Work", "Final"] && server.undo.count == 1)
            #expect(tab.selection == [key] && server.connected)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func queuedCaptionFollowsTheVerifiedMoveOfItsOpenFolder() async throws {
        try await fixture { root, _, session, server in
            let original = try makeFolder("Day", in: root)
            server.open(["Day"])
            try await eventually { !server.loading && server.fields.count == 1 }
            let photo = try #require(server.tab.focused)
            await session.holdSaves(true)
            defer { Task { await session.holdSaves(false) } }
            server.changeCaption("First", keys: [photo.id])
            server.applyMetadata()
            try await eventually { server.pending != nil }
            _ = try #require(server.changeFolder(["Day"], operation: .rename("Final")))
            server.changeCaption("Final caption", keys: [photo.id])
            server.applyMetadata()
            #expect(server.queued == 3)
            await session.holdSaves(false)
            try await eventually { !server.busy }
            let result = root.appending(path: "Final/One.jpg.xmp")
            #expect(try await XMPStore().read(result).metadata.caption == "Final caption")
            #expect(!FileManager.default.fileExists(atPath: original.path))
            #expect(server.tab.focus == photo.id && server.undo.count == 3 && server.unfinishedEdits.isEmpty)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try await XMPStore().read(result).metadata.caption == "First")
        }
    }

    @Test func folderOnServerMenuTargetsTheClickedBranchAndKeepsBothSidesOfAMove() async throws {
        try await fixture { root, _, session, server in
            try makeFolder("Day", in: root)
            try makeFolder("Filed", in: root)
            await server.checkFolder()
            let move = server.folderEdit(.moveServerFolder, at: ["Day"], in: .contactSheet)
            #expect(move.isEnabled)
            move.perform()
            let prompt = try #require(server.workspace?.serverFolderPrompt)
            await prompt.browse([])
            #expect(!prompt.canMove)
            prompt.path = ["Filed"]
            await prompt.browse(prompt.path)
            #expect(prompt.canMove)
            prompt.move()
            try await eventually { !server.busy }
            #expect(server.folders[[]] == ["Filed"] && server.path.isEmpty)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Filed/Day/One.jpg").path))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(server.folders[[]] == ["Day", "Filed"] && server.redo.count == 1)
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(server.folders[[]] == ["Filed"])
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func folderOnServerDuplicateRefreshesTheRecursiveSheetWithoutDownloads() async throws {
        try await fixture { root, _, session, server in
            let source = try makeFolder("Picks", in: root)
            try Data([37]).write(to: source.appendingPathComponent(".note"))
            server.open([], includingSubfolders: true)
            try await eventually { !server.loading }
            let action = server.folderEdit(.duplicateFolder, at: ["Picks"], in: .contactSheet)
            #expect(action.isEnabled)
            action.perform()
            try await eventually { !server.busy }
            #expect(server.connected && server.tab.visible.count == 3)
            #expect(server.folders[[]] == ["Picks", "Picks copy"])
            #expect(try Data(contentsOf: root.appendingPathComponent("Picks copy/.note")) == Data([37]))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(server.tab.visible.count == 2 && server.redo.count == 1)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func folderOnServerTrashOfOpenFolderShowsParentAndRecoversAfterRelaunch() async throws {
        try await fixture { root, workspace, session, server in
            let source = try makeFolder("Rejects", in: root)
            server.open(["Rejects"])
            try await eventually { !server.loading }
            let action = workspace.reviewCommandAction(.trashFolder, surfaceMode: .grid)
            #expect(action.isEnabled)
            await session.dropNextReply()
            action.perform()
            try await eventually { !server.busy && !server.connected }
            let job = try #require(server.pending)
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(workspace.leaveSlugServer())
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(review.connected && review.pending == nil && review.path.isEmpty)
            #expect(review.undo == [job])
            #expect(await session.receiptRequests == [job])
            review.showTrash()
            let browser = try #require(reopened.serverTrash)
            await browser.load()
            let batch = try #require(browser.batches?.first)
            #expect(batch.id == job && batch.isFolder && batch.examples == ["Rejects"])
            browser.restore(batch)
            try await eventually { !review.busy }
            #expect(review.connected && review.path == ["Rejects"] && review.redo.count == 1)
            #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("One.jpg").path))
            #expect(await session.copyPublications == 2)
        }
    }

    @Test func folderOnServerProtectsShortcutRootsAndEarlierWorkers() async throws {
        try await fixture { root, workspace, session, server in
            try makeFolder("Child", in: root)
            await server.checkFolder()
            let commands: [ShortcutCommand] = [.renameFolder, .moveServerFolder, .duplicateFolder, .trashFolder]
            for command in commands {
                #expect(!workspace.reviewCommandAction(command, surfaceMode: .grid).isEnabled)
                #expect(!server.folderEdit(command, at: ["Not listed"], in: .contactSheet).isEnabled)
            }
            server.writable = false
            #expect(!server.folderEdit(.renameFolder, at: ["Child"], in: .contactSheet).isEnabled)
            server.stop()
            await session.hideDuplicateSupport()
            let old = try await attach(workspace, session)
            #expect(!old.supportsFolderJobs)
            for command in commands {
                #expect(!old.folderEdit(command, at: ["Child"], in: .contactSheet).isEnabled)
            }
            #expect(old.folders[[]] == ["Child"])
        }
    }

    @Test func folderOnServerTracksOtherShortcutsAndNeverRedirectsARemovedFavorite() async throws {
        try await fixture { root, workspace, _, prior in
            prior.stop()
            try makeFolder("Trip/Day", in: root)
            let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
            let state = root.deletingLastPathComponent().appendingPathComponent("FolderState")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let session = try InProcessServer(root: root, state: state, peer: profile.namespace)
            let rootID = try await session.connect().root
            let attached = ServerFolder(profile: profile, root: rootID, path: [])
            let shortcut = ServerFolder(profile: profile, root: rootID, path: ["Trip", "Day"], name: "Morning")
            let day = ServerFolder(profile: profile, root: rootID, path: ["Trip"])
            for item in [attached, shortcut, day] { try workspace.serverFolders.add(item) }
            let server = ServerReview(workspace: workspace, session: session, location: attached)
            workspace.serverReview = server
            server.attach()
            server.open([])
            try await eventually { !server.loading }
            try await #require(server.changeFolder(["Trip"], operation: .rename("Wildlife"))).value
            #expect(workspace.serverFolders.items[1].path == ["Wildlife", "Day"])
            #expect(workspace.serverFolders.items[1].name == "Morning")
            #expect(workspace.serverFolders.items[2].name == "Wildlife")
            try await #require(server.changeFolder(["Wildlife"], operation: .trash)).value
            let moved = workspace.serverFolders.items[1]
            #expect(moved.parked == server.undo.last && moved.parked != nil)
            try makeFolder("Wildlife/Day", in: root)
            workspace.openServerFolder(moved)
            #expect(server.location?.id == attached.id && !server.loading)
            try FileManager.default.removeItem(at: root.appendingPathComponent("Wildlife"))
            workspace.notice = nil
            server.history(.undo)
            try await eventually { !server.busy }
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            #expect(reopened.serverFolders.items[1].parked == nil)
            #expect(reopened.serverFolders.items[1].id == shortcut.id)
            #expect(reopened.serverFolders.items[1].path == ["Wildlife", "Day"])
            workspace.openServerFolder(workspace.serverFolders.items[1])
            try await eventually { !server.loading }
            #expect(server.path == ["Wildlife", "Day"] && server.connected)
            #expect(!server.folderEdit(.trashFolder, at: server.path, in: .contactSheet).isEnabled)
        }
    }

    @Test func folderOnServerAllowsStopBeforePublishingTheDuplicate() async throws {
        try await fixture { root, workspace, session, server in
            try makeFolder("In progress", in: root)
            await server.checkFolder()
            await session.holdCopy(true)
            server.folderEdit(.duplicateFolder, at: ["In progress"], in: .contactSheet).perform()
            let deadline = ContinuousClock.now + .seconds(5)
            while await session.copyPublications == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let status = try #require(server.copyStatus)
            #expect(status.canStop && status.titleOverride == "Duplicate Folder")
            workspace.stopJob(status)
            await session.holdCopy(false)
            try await eventually { !server.busy }
            #expect(server.undo.isEmpty && server.pending == nil)
            #expect(server.message?.contains("Stopped before changing the folder.") == true)
            let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(!contents.contains("In progress copy") && !contents.contains(where: { $0.hasPrefix(".slug-folder-") }))
        }
    }

    @Test func folderOnServerMoveSearchAppearsOnlyInAServerFolder() {
        let candidates: [ShortcutCommand] = [.moveServerFolder, .openFolder, .renameFolder]
        let remote = CommandSearch.results(for: "Move Folder", among: candidates, bindings: [:], remote: true)
        let local = CommandSearch.results(for: "Move Folder", among: candidates, bindings: [:])
        #expect(remote.first?.command == .moveServerFolder)
        #expect(!local.contains(where: { $0.command == .moveServerFolder }))
    }
}
