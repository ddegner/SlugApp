import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func settleOrder(_ server: ServerReview) async throws {
        try await eventually { !server.busy && !server.loading && !server.tab.arrangementLoading }
        try #require(server.connected, "\(server.problem ?? "offline")")
    }

    private func replay(_ command: ShortcutCommand, workspace: Workspace, server: ServerReview,
                        mode: ReviewMode = .grid) async throws {
        let action = workspace.reviewCommandAction(command, surfaceMode: mode)
        try #require(action.isEnabled, "\(command) — \(action.disabledReason ?? "disabled")")
        action.perform()
        try await settleOrder(server)
    }

    @Test func remoteOrderPersistsOnThisMacAndNeverRequiresTheWriter() async throws {
        try await fixture(count: 4) { root, workspace, session, server in
            server.writable = false
            let tab = server.tab
            let original = tab.visible
            let ids = original.map(\.id)
            let before = try original.map { try Data(contentsOf: root.appending(path: $0.filename)) }
            tab.selection = [ids[1], ids[3]]
            tab.inspect(ids[3], in: .grid)
            let make = workspace.reviewCommandAction(.makeArrangement, surfaceMode: .grid)
            try #require(make.isEnabled)
            make.perform()
            try #require(workspace.canReorderArrangement(in: tab))
            try #require(workspace.moveArrangement(tab.selection, to: 0, in: tab))
            let order = ["A1.jpg", "A3.jpg", "A0.jpg", "A2.jpg"]
            #expect(tab.visible.map(\.filename) == order)
            #expect(tab.selection == [ids[1], ids[3]] && tab.focus == ids[3])
            try await replay(.undoReview, workspace: workspace, server: server)
            #expect(tab.visible == original)
            try await replay(.redoReview, workspace: workspace, server: server)
            #expect(tab.visible.map(\.filename) == order)
            #expect(tab.selection == [ids[1], ids[3]] && tab.focus == ids[3])
            #expect(await workspace.flushArrangementSaves())
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
            let key = try #require(tab.arrangementFolderIdentity)
            #expect(try await workspace.arrangementStore.load(for: key) == tab.arrangement)
            #expect(workspace.leaveSlugServer())
            await workspace.flushReviewSessions()?.value
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            try await settleOrder(review)
            #expect(review.tab.sort == .arrangement && review.tab.visible.map(\.filename) == order)
            reopened.reviewCommandAction(.sortFilename, surfaceMode: .grid).perform()
            #expect(review.tab.sort == .filename)
            let sort = reopened.reviewCommandAction(.sortArrangement, surfaceMode: .grid)
            try #require(sort.isEnabled)
            sort.perform()
            try await settleOrder(review)
            #expect(review.tab.arrangementFolderIdentity == key)
            #expect(review.tab.visible.map(\.filename) == order)
            #expect(Set(review.tab.visible.map(\.id)).isDisjoint(with: ids))
            #expect(await session.saveCount == 0)
            #expect(try original.map { try Data(contentsOf: root.appending(path: $0.filename)) } == before)
        }
    }

    @Test func layoutAndWorkerUndoFollowAcceptanceOrderAcrossAJPEGRewrite() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            let ids = tab.visible.map(\.id)
            let third = tab.visible[2]
            workspace.makeArrangement(in: tab)
            server.policy = .jpeg
            await session.holdSaves(true)
            let edit = try #require(workspace.registerReviewMark(.rating(5), for: [third], in: tab, mode: .grid))
            for _ in 0..<100 where await session.saveCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await session.saveCount == 1)
            let moved = workspace.moveArrangement([third.id], to: 0, in: tab)
            await session.holdSaves(false)
            await edit.value
            try #require(moved)
            try await settleOrder(server)
            #expect(tab.visible.map(\.id) == [ids[2], ids[0], ids[1]])
            #expect(tab.byID[third.id]?.primary.revision != third.primary.revision)
            try await replay(.undoReview, workspace: workspace, server: server)
            #expect(tab.visible.map(\.id) == ids)
            let saved = try #require(server.rows[third.id])
            #expect(try await session.value(saved.id).values.rating == 5)
            let stale = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
            try await replay(.undoReview, workspace: workspace, server: server)
            let restored = try #require(server.rows[third.id])
            #expect(try await session.value(restored.id).values.rating != 5)
            try await replay(.redoReview, workspace: workspace, server: server)
            stale.perform()
            #expect(!server.busy)
            try await replay(.redoReview, workspace: workspace, server: server)
            #expect(tab.visible.map(\.id) == [ids[2], ids[0], ids[1]])
            let final = try #require(server.rows[third.id])
            #expect(try await session.value(final.id).values.rating == 5)
            #expect(await session.saveCount == 1)
            #expect(await workspace.flushArrangementSaves())
        }
    }

    @Test func remoteLightTablePermutesOnlyTaggedSlotsAndCanResetGroups() async throws {
        try await fixture(count: 5) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 5 }
            let photos = tab.visible
            let ids = photos.map(\.id)
            await workspace.registerReviewMark(.tag(true), for: [photos[0], photos[2], photos[4]], in: tab, mode: .grid)?.value
            server.writable = false
            workspace.setFilenameQuery("A1", in: tab)
            tab.mode = .survey
            workspace.surveyHasFocus = true
            workspace.refreshSurvey(in: tab)
            try #require(tab.survey.frames.map(\.id) == [ids[0], ids[2], ids[4]])
            let rows = [[ids[4]], [ids[0], ids[2]]]
            try #require(workspace.moveSurveyPhotos(into: rows, in: tab))
            try await settleOrder(server)
            #expect(tab.visible.map(\.id) == [ids[1]])
            #expect(tab.survey.frames.map(\.id) == rows.flatMap { $0 })
            #expect(tab.arrangementIDs == [ids[4], ids[1], ids[0], ids[3], ids[2]])
            #expect(tab.survey.rowCounts == [1, 2])
            try await replay(.resetLightTable, workspace: workspace, server: server, mode: .survey)
            #expect(tab.survey.rowCounts == nil)
            try await replay(.undoReview, workspace: workspace, server: server, mode: .survey)
            #expect(tab.survey.rowCounts == [1, 2])
            try await replay(.undoReview, workspace: workspace, server: server, mode: .survey)
            #expect(tab.sort == .filename && tab.survey.rowCounts == nil)
            #expect(!workspace.reviewCommandAction(.undoReview, surfaceMode: .survey).isEnabled)
            try await replay(.redoReview, workspace: workspace, server: server, mode: .survey)
            #expect(tab.sort == .arrangement && tab.survey.rowCounts == [1, 2])
            #expect(tab.survey.frames.map(\.id) == rows.flatMap { $0 })
            #expect(await session.saveCount == 1)
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
            #expect(await workspace.flushArrangementSaves())
        }
    }

    @Test func savedRemoteReviewRestoresOnlyMatchingSelectionsAndKeepsHistoryPrivate() async throws {
        try await fixture(count: 5) { root, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 5 }
            let photos = tab.visible
            let prior = Set(photos.map(\.id))
            let focus = photos[1], reference = photos[3], last = photos[4]
            tab.reverse = true
            tab.scope = .selected
            tab.selection = [focus.id, reference.id, last.id]
            tab.reference = reference.id
            workspace.setFilenameQuery("A", in: tab)
            workspace.updateVisible(in: tab)
            tab.inspect(focus.id, in: .grid)
            tab.contactSheetViewportY = 200
            let folder = try #require(tab.serverFolderKey)
            let expected = Set([focus, reference, last].compactMap { server.rows[$0.id]?.id })
            try #require(workspace.leaveSlugServer())
            await workspace.flushReviewSessions()?.value
            let support = workspace.pendingServerSave.deletingLastPathComponent()
            let file = try Data(contentsOf: support.appending(path: "ReviewSessions.json"))
            let settings = try JSONDecoder().decode([SavedReviewSession].self, from: file)
            let record = try #require(settings.first { $0.folderPath == folder })
            #expect(record.images.isEmpty && record.selectedIDs == expected)
            #expect(!String(decoding: file, as: UTF8.self).contains("test-client"))
            #expect(folder.hasPrefix("slug:") && !folder.contains("Photos"))

            let replacement = try Data(contentsOf: root.appending(path: "A0.jpg"))
            try replacement.write(to: root.appending(path: reference.filename), options: .atomic)
            let reopened = testWorkspace(supportDirectory: support)
            let review = try await attach(reopened, session)
            defer { review.stop() }
            let restored = review.tab
            try await eventually { !restored.isRestoringReviewPosition }
            #expect(restored.reverse && restored.scope == .selected && restored.filenameQuery == "A")
            #expect(restored.visible.map(\.filename) == ["A4.jpg", "A1.jpg"])
            #expect(restored.selection == Set(restored.visible.map(\.id)))
            #expect(restored.selection.isDisjoint(with: prior))
            #expect(restored.focused?.filename == focus.filename && restored.reference == nil)
            #expect(restored.contactSheetViewportY == 200)
            #expect(review.navigation.back.isEmpty && review.navigation.forward.isEmpty)
            #expect(!reopened.reviewCommandAction(.undoReview, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func serverPositionsAreScopedToPeerArchiveAndSharedFolder() throws {
        let day = ServerFolderHistory.key(peer: "one", root: "main", path: ["Trip", "Day"])
        #expect(day != ServerFolderHistory.key(peer: "two", root: "main", path: ["Trip", "Day"]))
        #expect(day != ServerFolderHistory.key(peer: "one", root: "backup", path: ["Trip", "Day"]))
        #expect(day != ServerFolderHistory.key(peer: "one", root: "main", path: ["Other", "Day"]))
    }

    @Test func returningToAnArrangedServerFolderReconcilesNewAndReplacedImages() async throws {
        try await fixture(count: 3) { root, workspace, _, server in
            let tab = server.tab
            let photos = tab.visible
            let key = try #require(tab.arrangementFolderIdentity)
            workspace.makeArrangement(in: tab)
            try #require(workspace.moveArrangement([photos[2].id], to: 0, in: tab))
            tab.selection = [photos[0].id]
            tab.inspect(photos[0].id, in: .grid)
            let child = root.appending(path: "Day Two")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: child.appending(path: "A0.jpg"))
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: root.appending(path: "000.jpg"))
            await server.checkFolder()
            try await settleOrder(server)
            #expect(tab.visible.map(\.filename) == ["A2.jpg", "A0.jpg", "A1.jpg", "000.jpg"])
            #expect(tab.focus == photos[0].id && tab.selection == [photos[0].id])
            #expect(await workspace.flushArrangementSaves())
            try await replay(.undoReview, workspace: workspace, server: server)
            #expect(tab.visible.map(\.filename) == ["A0.jpg", "A1.jpg", "A2.jpg", "000.jpg"])
            try await replay(.redoReview, workspace: workspace, server: server)
            #expect(tab.visible.map(\.filename) == ["A2.jpg", "A0.jpg", "A1.jpg", "000.jpg"])
            let oldUndo = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
            server.open(["Day Two"])
            try await settleOrder(server)
            #expect(server.tab.arrangementFolderIdentity != key)
            oldUndo.perform()
            await workspace.reviewUndoTask?.value
            #expect(server.path == ["Day Two"] && workspace.workspaceHistoryAction(.redo).isEnabled)
            try await replay(.redoReview, workspace: workspace, server: server)
            let data = try Data(contentsOf: root.appending(path: "A0.jpg"))
            try data.write(to: root.appending(path: "A2.jpg"), options: .atomic)
            server.open([], history: .back)
            try await settleOrder(server)
            #expect(server.tab.arrangementFolderIdentity == key && server.tab.sort == .arrangement)
            #expect(server.tab.visible.map(\.filename) == ["A0.jpg", "A1.jpg", "000.jpg", "A2.jpg"])
            #expect(await workspace.flushArrangementSaves())
        }
    }

    @Test func receiptRebindsAnArrangementAfterLosingAnEmbeddedSaveReplyAndReopening() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            let last = tab.visible[2]
            workspace.makeArrangement(in: tab)
            try #require(workspace.moveArrangement([last.id], to: 0, in: tab))
            #expect(await workspace.flushArrangementSaves())
            tab.selection = [last.id, tab.visible[1].id]
            tab.scope = .selected
            tab.reference = last.id
            workspace.updateVisible(in: tab)
            tab.inspect(last.id, in: .grid)
            server.policy = .jpeg
            await session.dropNextReply()
            await workspace.registerReviewMark(.rating(3), for: [last], in: tab, mode: .grid)?.value
            try #require(!server.connected && server.pending != nil && workspace.leaveSlugServer())
            await workspace.flushReviewSessions()?.value
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            try await settleOrder(review)
            #expect(review.tab.sort == .arrangement && review.tab.scope == .selected)
            #expect(review.tab.visible.map(\.filename) == ["A2.jpg", "A0.jpg"])
            #expect(review.tab.focused?.filename == last.filename)
            #expect(review.tab.reference == review.tab.focus && review.tab.selection.count == 2)
            review.tab.scope = .all
            reopened.updateVisible(in: review.tab)
            #expect(review.tab.visible.map(\.filename) == ["A2.jpg", "A0.jpg", "A1.jpg"])
            #expect(await session.saveCount == 1 && review.undo.count == 1)
            try await replay(.undoReview, workspace: reopened, server: review)
            #expect(review.tab.visible.map(\.filename) == ["A2.jpg", "A0.jpg", "A1.jpg"])
            #expect(await reopened.flushArrangementSaves())
        }
    }
}
