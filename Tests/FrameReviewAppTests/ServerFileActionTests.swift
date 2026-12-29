import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func duplicateOnServerFollowsInspectionAndPublishesChangesWithoutMovingFocus() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            let group = Set(tab.visible.prefix(2).map(\.id))
            let subject = tab.visible[2]
            tab.selection = group
            tab.inspect(subject.id, in: .preview)
            server.includeCompanions = false
            let action = workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .preview)
            try #require(action.isEnabled)
            action.perform()
            try await eventually { !server.busy && tab.visible.count == 4 }
            let file = root.appendingPathComponent("A2 copy.jpg")
            #expect(try Data(contentsOf: file) == Data(contentsOf: root.appendingPathComponent("A2.jpg")))
            #expect(tab.selection == group && tab.previewFocus == subject.id)
            #expect(server.historyStore.next(.undo)?.name == "Duplicate Photos")
            #expect(await session.downloads.isEmpty)
            server.history(.undo)
            try await eventually { !server.busy && tab.visible.count == 3 }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(server.historyStore.next(.redo)?.name == "Duplicate Photos")
            server.history(.redo)
            try await eventually { !server.busy && tab.visible.count == 4 }
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(tab.selection == group)
        }
    }

    @Test func duplicateOnServerKeepsSidecarsAndHandlesAStoppedSelection() async throws {
        try await fixture(count: 3, seed: ReviewMarkValue.tag(true).patch) { root, workspace, session, server in
            server.includeCompanions = false
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            await session.holdCopy(true)
            workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid).perform()
            let end = ContinuousClock.now + .seconds(5)
            while await session.copyPublications == 0 && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            let status = try #require(server.copyStatus)
            #expect(status.titleOverride == "Duplicate Photos" && status.canStop)
            workspace.stopJob(status)
            await session.holdCopy(false)
            try await eventually { !server.busy && tab.visible.count == 4 }
            let copied = root.appendingPathComponent("A0 copy.jpg.xmp")
            #expect(try Data(contentsOf: copied) == Data(contentsOf: root.appendingPathComponent("A0.jpg.xmp")))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A1 copy.jpg").path))
            #expect(server.undo.count == 1 && server.pending == nil)
            server.history(.undo)
            try await eventually { !server.busy && tab.visible.count == 3 }
            #expect(!FileManager.default.fileExists(atPath: copied.path))
        }
    }

    @Test func duplicateOnServerRecoversItsOwnReceiptAfterRelaunch() async throws {
        try await fixture { root, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            await session.dropNextReply()
            server.duplicateAction(in: .grid).perform()
            try await eventually { !server.busy && !server.connected }
            let job = try #require(server.pending)
            #expect(workspace.leaveSlugServer())
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(review.undo == [job] && review.historyStore.next(.undo)?.name == "Duplicate Photos")
            #expect(review.tab.visible.count == 2)
            #expect(await session.copyPublications == 1)
            review.history(.undo)
            try await eventually { !review.busy && review.tab.visible.count == 1 }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0 copy.jpg").path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg").path))
        }
    }

    @Test func duplicateOnServerRequiresAnIssuedSelectionAndACompatibleWriter() async throws {
        try await fixture { _, workspace, session, server in
            server.tab.selection = []
            #expect(!server.duplicateAction(in: .grid).isEnabled)
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.writable = false
            #expect(!server.duplicateAction(in: .grid).isEnabled)
            server.stop()
            await session.hideDuplicateSupport()
            let legacy = try await attach(workspace, session)
            legacy.tab.selection = Set(legacy.tab.visible.map(\.id))
            #expect(!legacy.supportsDuplicatePhotos && !legacy.duplicateAction(in: .grid).isEnabled)
            #expect(!legacy.supportsRenamePhotos && !legacy.supportsTrashPhotos && !legacy.canShowTrash)
            #expect(!legacy.trashAction(legacy.tab.visible).isEnabled)
            #expect(legacy.copyAction(in: .grid).isEnabled && legacy.downloadAction.isEnabled)
        }
    }

    @Test func renameOnServerUsesTheExistingWindowAndRetainsKeysMarksAndUnselectedPhotos() async throws {
        try await fixture(count: 3, seed: ReviewMarkValue.tag(true).patch) { root, workspace, session, server in
            let tab = server.tab
            let original = tab.visible
            let selected = Set(original.prefix(2).map(\.id))
            tab.selection = selected
            tab.inspect(original[0].id, in: .grid)
            try await eventually { server.fields[original[0].id]?.tagged == true }
            let action = workspace.reviewCommandAction(.rename, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            let draft = try #require(workspace.dialog as? RenameDraft)
            #expect(draft.renameCaptures.map(\.id) == original.prefix(2).map(\.id))
            draft.renamePattern = "{slug}_{sequence}_{original}"
            draft.renameSlug = "Game"
            draft.renameNumber = "009"
            try await #require(workspace.submitPhotoTransfer(draft)).value
            #expect(workspace.dialog == nil && server.undo.count == 1)
            #expect(tab.byID[original[0].id]?.filename == "Game_009_A0.jpg")
            #expect(tab.byID[original[1].id]?.filename == "Game_010_A1.jpg")
            #expect(tab.byID[original[2].id] == original[2])
            #expect(tab.selection == selected && tab.focus == original[0].id && tab.arrivals.isEmpty)
            #expect(server.fields[original[0].id]?.tagged == true)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Game_009_A0.jpg.xmp").path))
            #expect(server.historyStore.next(.undo)?.name == "Rename Photos")
            #expect(await session.downloads.isEmpty)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.byID[original[0].id]?.filename == original[0].filename)
            #expect(tab.selection == selected && tab.focus == original[0].id && tab.arrivals.isEmpty)
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(tab.byID[original[0].id]?.filename == "Game_009_A0.jpg")
            #expect(tab.selection == selected)
        }
    }

    @Test func renameOnServerFollowsInspectedPhotoAndRejectsAChangedDraft() async throws {
        try await fixture(count: 3) { root, workspace, _, server in
            let tab = server.tab
            let group = Set(tab.visible.prefix(2).map(\.id))
            let subject = tab.visible[2]
            tab.selection = group
            tab.inspect(subject.id, in: .preview)
            let action = workspace.reviewCommandAction(.rename, surfaceMode: .preview)
            try #require(action.isEnabled)
            action.perform()
            let draft = try #require(workspace.dialog as? RenameDraft)
            #expect(draft.renameCaptures == [subject])
            draft.renamePattern = "Edited"
            try await #require(workspace.submitPhotoTransfer(draft)).value
            #expect(tab.previewFocus == subject.id && tab.selection == group)
            let moved = try #require(tab.byID[subject.id])
            #expect(moved.filename == "Edited.jpg")
            try await #require(workspace.renamePhotoInline(moved, name: "Ready.jpg", in: tab)).value
            #expect(tab.byID[subject.id]?.filename == "Ready.jpg")
            #expect(server.undo.count == 2)
            server.history(.undo)
            try await eventually { !server.busy }
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.byID[subject.id]?.filename == "A2.jpg")
            #expect(tab.selection == group && tab.previewFocus == subject.id)
            workspace.reviewCommandAction(.rename, surfaceMode: .preview).perform()
            let changed = try #require(workspace.dialog as? RenameDraft)
            changed.renamePattern = "Should not publish"
            try Data([7]).write(to: root.appendingPathComponent("A2.jpg"), options: .atomic)
            try await #require(workspace.submitPhotoTransfer(changed)).value
            #expect(server.message != nil && server.undo.isEmpty && server.pending == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Should not publish.jpg").path))
        }
    }

    @Test func renameOnServerReconcilesLostReplyAndUndoAfterReconnect() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let tab = server.tab
            let original = tab.visible[1]
            tab.selection = [original.id]
            tab.inspect(original.id, in: .grid)
            await session.dropNextReply()
            try await #require(workspace.renamePhotoInline(original, stem: "Final", in: tab)).value
            let job = try #require(server.pending)
            #expect(!server.connected)
            server.open([])
            try await eventually { !server.loading }
            #expect(server.connected && server.undo == [job] && server.pending == nil)
            #expect(tab.byID[original.id]?.filename == "Final.jpg")
            #expect(tab.selection == [original.id])
            #expect(await session.copyPublications == 1)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.byID[original.id]?.filename == original.filename)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Final.jpg").path))
        }
    }

    @Test func renameOnServerAllowsUndoAcrossMetadataAndDuplicateHistory() async throws {
        try await fixture(count: 1, seed: ReviewMarkValue.tag(true).patch) { root, workspace, _, server in
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            server.duplicateAction(in: .grid).perform()
            try await eventually { !server.busy && tab.visible.count == 2 }
            let copy = try #require(tab.visible.first { $0.filename == "A0 copy.jpg" })
            try await #require(workspace.renamePhotoInline(copy, stem: "Variant", in: tab)).value
            server.requestFields([copy.id])
            try await eventually { server.fields[copy.id]?.tagged == true }
            server.changeCaption("New caption", keys: [copy.id])
            server.applyMetadata()
            try await eventually { !server.busy && server.undo.count == 3 }
            for _ in 0..<3 {
                server.history(.undo)
                try await eventually { !server.busy }
            }
            #expect(server.undo.isEmpty && server.redo.count == 3)
            #expect(tab.visible.map(\.filename) == ["A0.jpg"])
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0 copy.jpg.xmp").path))
            for _ in 0..<3 {
                server.history(.redo)
                try await eventually { !server.busy }
            }
            #expect(server.redo.isEmpty && server.undo.count == 3)
            let restored = try #require(tab.visible.first { $0.filename == "Variant.jpg" })
            server.requestFields([restored.id])
            try await eventually { server.fields[restored.id]?.values.caption == "New caption" }
        }
    }

    @Test func trashOnServerFollowsPreviewAndUndoesACompleteCapture() async throws {
        try await fixture(count: 3, seed: ReviewMarkValue.tag(true).patch) { root, workspace, session, server in
            let tab = server.tab
            let photos = tab.visible
            tab.selection = [photos[2].id]
            tab.inspect(photos[0].id, in: .preview)
            let action = workspace.reviewCommandAction(.moveToTrash, surfaceMode: .preview)
            #expect(action.isEnabled && action.title == "Move to Server Trash")
            let sidecar = root.appendingPathComponent("A0.jpg.xmp")
            let bytes = try Data(contentsOf: sidecar)
            action.perform()
            #expect(tab.pendingTrashIDs == [photos[0].id])
            #expect(tab.visible.map(\.filename) == ["A1.jpg", "A2.jpg"])
            try await eventually { !server.busy }
            #expect(tab.pendingTrashIDs.isEmpty && server.undo.count == 1)
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            #expect(await session.downloads.isEmpty)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.visible.count == 3 && server.redo.count == 1)
            #expect(try Data(contentsOf: sidecar) == bytes)
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(tab.visible.map(\.filename) == ["A1.jpg", "A2.jpg"])
        }
    }

    @Test func trashOnServerQueuesDistinctPhotosAndStopsAWaitingRequest() async throws {
        try await fixture(count: 4) { _, workspace, session, server in
            let tab = server.tab
            await session.holdCopy(true)
            for photo in Array(tab.visible.prefix(3)) {
                tab.selection = [photo.id]
                let action = workspace.reviewCommandAction(.moveToTrash, surfaceMode: .grid)
                #expect(action.isEnabled)
                action.perform()
            }
            #expect(server.commands.dropFirst().count == 2 && tab.visible.map(\.filename) == ["A3.jpg"])
            let second = try #require(server.commands.dropFirst().first?.status)
            workspace.stopJob(second)
            await session.holdCopy(false)
            try await eventually { !server.busy }
            #expect(tab.visible.map(\.filename) == ["A1.jpg", "A3.jpg"])
            #expect(server.commands.isEmpty && server.undo.count == 2)
            #expect(await session.copyPublications == 2)
            for _ in 0..<2 {
                server.history(.undo)
                try await eventually { !server.busy }
            }
            #expect(tab.visible.count == 4 && tab.pendingTrashIDs.isEmpty)
        }
    }

    @Test func trashOnServerRestoresOlderBatchesAndRetainsOtherHistory() async throws {
        try await fixture(count: 3) { _, workspace, _, server in
            let tab = server.tab
            for photo in Array(tab.visible.prefix(2)) {
                server.trashAction([photo]).perform()
                try await eventually { !server.busy }
            }
            let oldest = try #require(server.undo.first)
            server.showTrash()
            let browser = try #require(workspace.serverTrash)
            await browser.load()
            let batch = try #require(browser.batches?.first { $0.id == oldest })
            #expect(browser.batches?.count == 2 && batch.count == 1)
            server.writable = false
            #expect(!browser.canRestore(batch))
            server.writable = true
            browser.restore(batch)
            try await eventually { !server.busy }
            #expect(workspace.serverTrash == nil)
            #expect(tab.visible.map(\.filename) == ["A0.jpg", "A2.jpg"])
            #expect(server.undo.count == 2 && !server.undo.contains(oldest))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.visible.map(\.filename) == ["A2.jpg"])
        }
    }

    @Test func trashOnServerRecoversLostReplyAndRestoresAfterLeavingTheFolder() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            await session.dropNextReply()
            server.trashAction([server.tab.visible[0]]).perform()
            try await eventually { !server.busy && !server.connected }
            let job = try #require(server.pending)
            server.open([])
            try await eventually { !server.loading }
            #expect(server.connected && server.undo == [job] && server.tab.visible.count == 1)
            #expect(workspace.leaveSlugServer())
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(review.undo.isEmpty)
            review.showTrash()
            let browser = try #require(reopened.serverTrash)
            await browser.load()
            let batch = try #require(browser.batches?.first)
            #expect(batch.id == job)
            browser.restore(batch)
            try await eventually { !review.busy }
            #expect(review.tab.visible.count == 2 && review.undo.count == 1)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg").path))
            #expect(await session.copyPublications == 2)
        }
    }

    @Test func trashOnServerStopsBetweenPhotosAndRevealsTheRest() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            await session.holdCopy(true)
            server.trashAction(tab.visible).perform()
            #expect(tab.visible.isEmpty)
            let end = ContinuousClock.now + .seconds(5)
            while await session.copyPublications == 0 && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            let status = try #require(server.copyStatus)
            #expect(status.canStop)
            workspace.stopJob(status)
            await session.holdCopy(false)
            try await eventually { !server.busy }
            #expect(tab.pendingTrashIDs.isEmpty && tab.visible.map(\.filename) == ["A1.jpg", "A2.jpg"])
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg").path))
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(tab.visible.count == 3)
        }
    }

    @Test func trashOnServerKeepsUnchangedPreviewAndFieldPreloadsThroughFileCommands() async throws {
        try await fixture(count: 24) { _, workspace, session, server in
            try await verifyServerPreloads(workspace, session, server) { tab in
                tab.selection = [tab.visible[0].id]
                server.duplicateAction(in: .grid).perform()
                try await eventually { !server.busy }
                let copy = try #require(tab.visible.first { $0.filename == "A0 copy.jpg" })
                try await #require(workspace.renamePhotoInline(copy, stem: "Spare", in: tab)).value
                let renamed = try #require(tab.byID[copy.id])
                server.trashAction([renamed]).perform()
                try await eventually { !server.busy }
                #expect(server.undo.count == 3 && tab.visible.count == 24)
            }
        }
    }

    func verifyServerPreloads(_ workspace: Workspace, _ session: InProcessServer, _ server: ServerReview,
                              change: (ReviewTab) async throws -> Void) async throws {
        let tab = server.tab
        try await eventually { server.fields.count == 12 }
        let next = tab.visible[16]
        let neighbors = [tab.visible[14].id, next.id]
        let remote = Set(neighbors.compactMap { server.rows[$0]?.id })
        let media = workspace.media
        await session.renderPreviews(using: media)
        let tile = reviewRequest(next, representation: .thumbnail, pixels: 192, pairedJPEG: true)
        let fit = reviewRequest(next, representation: .fit, pixels: 2048, pairedJPEG: true)
        _ = try await media.image(for: tile, priority: .prefetch)
        _ = try await media.image(for: fit, priority: .previewFitLookahead)
        server.prepareNeighbors(neighbors)
        try await eventually { server.preparedFields.count == 2 }
        let reads = await session.reads.filter(remote.contains)
        #expect(reads.count == 2)
        try await change(tab)
        #expect(media.peekCachedGridThumbnail(for: tile) != nil && media.peekCachedImage(for: fit) != nil)
        _ = try await media.image(for: tile, priority: .visible)
        _ = try await media.image(for: fit, priority: .preview)
        server.requestFields(neighbors)
        #expect(neighbors.allSatisfy { server.fields[$0] != nil })
        #expect(await session.reads.filter(remote.contains) == reads)
        #expect(await session.previews == [384, 2048])
        #expect(await session.downloads.isEmpty)
    }
}
