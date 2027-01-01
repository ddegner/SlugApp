import AppKit
import SwiftUI
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func openServerCopy(_ server: ServerReview, _ mode: ReviewMode = .grid) async throws -> ServerCopyDraft {
        let action = server.copyAction(in: mode)
        try #require(action.isEnabled)
        action.perform()
        let draft = try #require(server.workspace?.serverCopyDraft)
        await draft.browse(draft.path)
        try #require(draft.parent != nil)
        return draft
    }

    @Test func serverCopyTargetsTheInspectedPhotoAndKeepsTheSourcesAndFields() async throws {
        try await fixture(count: 3, seed: ReviewMarkValue.tag(true).patch) { root, workspace, session, server in
            let photos = server.tab.visible
            let keys = photos.prefix(2).map(\.id)
            let focus = photos[2].id
            server.tab.selection = Set(keys)
            server.tab.inspect(focus, in: .preview)
            try await eventually { server.fields[keys[0]] != nil }
            let original = server.rows
            let inspecting = try await openServerCopy(server, .preview)
            #expect(inspecting.keys == [focus])
            #expect(inspecting.parent?.path == [])
            workspace.serverCopyDraft = nil
            let draft = try await openServerCopy(server)
            #expect(draft.keys == keys)
            #expect(draft.count(.rawOnly) == 0 && draft.items(.rawOnly).isEmpty)
            #expect(draft.count(.jpegOnly) == 2 && draft.items(.jpegOnly).count == 2)
            #expect(draft.count(nil) == 2)
            let sheet = NSHostingView(rootView: ServerCopySheet(draft: draft))
            #expect(sheet.fittingSize.width >= 440 && sheet.fittingSize.height > 300)
            draft.options.subfolderPattern = "{slug}_Desk"
            draft.options.slug = "Game"
            draft.saveTemplate = true
            #expect(try draft.folderName() == "Game_Desk")
            let work = try #require(draft.submit())
            await work.value
            try await eventually { !server.busy }
            #expect(server.rows == original && server.fields[keys[0]]?.tagged == true)
            #expect(await session.downloads.isEmpty)
            #expect(server.undo.count == 1 && server.pending == nil)
            #expect(workspace.saved.serverCopyTemplates?.first?.options.chosenFolderPath == nil)
            let folder = root.appendingPathComponent("Game_Desk")
            let fm = FileManager.default
            #expect(try Set(fm.contentsOfDirectory(atPath: folder.path)) == ["A0.jpg", "A0.jpg.xmp", "A1.jpg"])
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(server.redo.count == 1)
            #expect(!fm.fileExists(atPath: folder.appendingPathComponent("A0.jpg").path))
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(server.undo.count == 1)
            #expect(try Data(contentsOf: folder.appendingPathComponent("A0.jpg")) == Data(contentsOf: root.appendingPathComponent("A0.jpg")))
            let restored = try await openServerCopy(server)
            let template = try #require(restored.templates.first)
            restored.apply(template)
            #expect(try restored.folderName() == "Game_Desk")
            restored.remove(template)
            #expect(restored.templates.isEmpty)
            workspace.serverCopyDraft = nil
        }
    }

    @Test func serverCopyCanStopAtAConfirmedPhotoAndUndoOnlyThatCopy() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let draft = try await openServerCopy(server)
            await session.holdCopy(true)
            let work = try #require(draft.submit())
            let end = ContinuousClock.now + .seconds(5)
            while await session.copyPublications == 0 && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            let status = try #require(server.copyStatus)
            #expect(status.canStop && server.canEdit && server.canNavigate)
            workspace.stopJob(status)
            #expect(server.copyStatus?.phase == .stopping)
            await session.holdCopy(false)
            await work.value
            let path = root.appendingPathComponent("Edit").path
            #expect(try FileManager.default.contentsOfDirectory(atPath: path) == ["A0.jpg"])
            #expect(server.copyStatus == nil && server.undo.count == 1)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(try FileManager.default.contentsOfDirectory(atPath: path).allSatisfy { $0.hasPrefix(".") })
        }
    }

    @Test func serverCopyLostReplyRecoversWithoutAnotherPublication() async throws {
        try await fixture { root, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let draft = try await openServerCopy(server)
            await session.dropNextReply()
            let work = try #require(draft.submit())
            await work.value
            let job = try #require(server.pending)
            #expect(!server.connected && workspace.leaveSlugServer())
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(await session.copyPublications == 1)
            #expect(review.undo == [job] && review.pending == nil)
            #expect(try PendingServerSave.read(at: workspace.pendingServerSave) == nil)
            review.history(.undo)
            try await eventually { !review.busy }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Edit/A0.jpg").path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg").path))
        }
    }

    @Test func serverCopyRefusesStaleSourcesAndRespectsReadOnlyAcrossPatches() async throws {
        try await fixture { root, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let draft = try await openServerCopy(server)
            draft.options.subfolderPattern = "../Outside"
            #expect(draft.problem != nil && draft.submit() == nil)
            draft.options.subfolderPattern = "Edit"
            try Data([0]).write(to: root.appendingPathComponent("A0.jpg"), options: .atomic)
            let work = try #require(draft.submit())
            await work.value
            #expect(server.pending == nil && server.undo.isEmpty && server.message != nil)
            #expect(await session.copyPublications == 0)
            server.writable = false
            #expect(!server.copyAction(in: .grid).isEnabled && server.downloadAction(in: .grid).isEnabled)
            server.stop()
            await session.changeAppPatch()
            let updated = try await attach(workspace, session)
            updated.tab.selection = Set(updated.tab.visible.map(\.id))
            #expect(updated.copyAction(in: .grid).isEnabled)
            #expect(updated.downloadAction(in: .grid).isEnabled)
        }
    }

    @Test func serverCopyCanOpenNestedCopiesAndReusesOnlyTheLocalPattern() async throws {
        try await fixture { root, workspace, session, server in
            let fm = FileManager.default
            let parent = root.appendingPathComponent("Day 1")
            let target = root.appendingPathComponent("Delivery")
            for folder in [parent, target] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
            try fm.copyItem(at: root.appendingPathComponent("A0.jpg"), to: parent.appendingPathComponent("A0.jpg"))
            workspace.reviewCommandAction(.includeSubfolders, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let action = workspace.reviewCommandAction(.copyOnServer, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            let draft = try #require(workspace.serverCopyDraft)
            try #require(draft.nested && draft.keepSubfolders)
            draft.path = ["Delivery"]
            await draft.browse(draft.path)
            draft.apply(.init(destination: .chosenFolder, chosenFolderPath: "/MacOnly", subfolderPattern: "Desk",
                              components: .jpegOnly, completion: .open))
            #expect(draft.options.chosenFolderPath == nil && draft.parent?.path == ["Delivery"])
            let work = try #require(draft.submit())
            await work.value
            try await eventually { !server.loading && server.path == ["Delivery", "Desk"] }
            #expect(server.tab.includesSubfolders && server.tab.visible.count == 2)
            let destination = server.tab
            workspace.workspaceHistoryAction(.undo).perform()
            try await eventually { !server.busy }
            #expect(server.tab === destination && server.path == ["Delivery", "Desk"])
            #expect(server.tab.visible.isEmpty && server.redo.count == 1)
            #expect(!fm.fileExists(atPath: target.appendingPathComponent("Desk/Day 1/A0.jpg").path))
            workspace.workspaceHistoryAction(.redo).perform()
            try await eventually { !server.busy }
            #expect(server.tab === destination && server.tab.visible.count == 2)
            #expect(try Data(contentsOf: target.appendingPathComponent("Desk/Day 1/A0.jpg")) ==
                    Data(contentsOf: parent.appendingPathComponent("A0.jpg")))
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func serverCopySearchKeepsDownloadAndServerTargetsDistinct() {
        let choices: [ShortcutCommand] = [.copyPhotos, .copyOnServer]
        func first(_ query: String, remote: Bool) -> ShortcutCommand? {
            CommandSearch.results(for: query, among: choices, bindings: [:], remote: remote).first?.command
        }
        #expect(first("Copy on Server", remote: true) == .copyOnServer)
        #expect(first("Download Selected", remote: true) == .copyPhotos)
        #expect(first("Copy Photos", remote: false) == .copyPhotos)
        #expect(first("Copy on Server", remote: false) != .copyOnServer)
    }

    @Test func serverCopyReusesPrefetchedThumbnailsFitAndNeighborFields() async throws {
        try await fixture(count: 24) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 12 }
            tab.selection = [tab.visible[0].id]
            let next = tab.visible[16]
            let neighbors = [tab.visible[14].id, next.id]
            let media = workspace.media
            await session.renderPreviews(using: media)
            let tile = reviewRequest(next, representation: .thumbnail, pixels: 192, pairedJPEG: true)
            let fit = reviewRequest(next, representation: .fit, pixels: 2048, pairedJPEG: true)
            _ = try await media.image(for: tile, priority: .prefetch)
            _ = try await media.image(for: fit, priority: .previewFitLookahead)
            server.prepareNeighbors(neighbors)
            try await eventually { server.preparedFields.count == 2 }
            let reads = await session.reads
            let draft = try await openServerCopy(server)
            let work = try #require(draft.submit())
            await work.value
            await server.checkFolder()
            #expect(server.folders[[]] == ["Edit"])
            #expect(media.peekCachedGridThumbnail(for: tile) != nil && media.peekCachedImage(for: fit) != nil)
            _ = try await media.image(for: tile, priority: .visible)
            _ = try await media.image(for: fit, priority: .preview)
            server.requestFields(neighbors)
            #expect(neighbors.allSatisfy { server.fields[$0] != nil })
            #expect(await session.reads == reads)
            #expect(await session.previews == [384, 2048])
            #expect(await session.downloads.isEmpty)
        }
    }
}
