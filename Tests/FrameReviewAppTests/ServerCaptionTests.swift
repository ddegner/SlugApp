import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func remoteNeighborsStayPrivateUntilClaimedAndFollowTheCaptionShortlist() async throws {
        try await fixture(count: 32) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 12 }
            tab.mode = .preview
            workspace.surveyHasFocus = true
            let photos = tab.visible
            let current = photos[20]
            let adjacent = [photos[19].id, photos[21].id]
            tab.inspect(current.id, in: .preview)
            server.requestFields([current.id])
            try await eventually { server.fields[current.id] != nil }
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: false)
            try await eventually { Set(server.preparedFields.keys) == Set(adjacent) }
            #expect(server.fields.count == 13)
            #expect(!server.dirty && !server.readyForEditing([adjacent[0]]))
            #expect(workspace.draftStore.existingSession(for: adjacent[0]) == nil)
            #expect(workspace.marksStore.entry(for: adjacent[0]).rating == nil)

            tab.selection = [photos[14].id, current.id, photos[25].id]
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: true)
            try await eventually { Set(server.preparedFields.keys) == [photos[14].id, photos[25].id] }
            let reads = await session.reads
            #expect(reads.count == 17)
            workspace.saveMetadata(current, advance: true, surfaceMode: .preview)
            #expect(tab.focused?.id == photos[25].id && tab.selection.count == 3)
            #expect(server.readyForEditing([photos[25].id]))
            #expect(await session.reads == reads)
            #expect(await session.saveCount == 0)
            workspace.setMetadataReadOrder(.jpegSidecarRAW)
            #expect(server.preparedFields.isEmpty)
            try await eventually { server.fields.count == 14 }
            #expect(server.fields[photos[14].id] == nil)
        }
    }

    @Test func focusedReadClaimsAnInFlightPredictionAndDropsTheOtherNeighbor() async throws {
        try await fixture(count: 24) { _, workspace, session, server in
            try await eventually { server.fields.count == 12 }
            let tab = server.tab
            let photos = tab.visible
            tab.mode = .preview
            workspace.surveyHasFocus = true
            tab.inspect(photos[17].id, in: .preview)
            server.requestFields([photos[17].id])
            try await eventually { server.fields.count == 13 }
            await session.delayReads(true)
            workspace.prepareMetadataNeighbors(in: tab, from: photos[17].id, surfaceMode: .preview, editingCaption: false)
            let deadline = ContinuousClock.now + .seconds(3)
            while await session.startedFields.count < 15 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let key = photos[18].id
            let row = try #require(server.rows[key])
            tab.inspect(key, in: .preview)
            server.requestFields([key])
            server.clearNeighbors()
            await session.delayReads(false)
            try await eventually { server.fields[key] != nil }
            #expect(server.preparedFields.isEmpty && server.fields[photos[16].id] == nil)
            #expect(await session.reads.filter { $0 == row.id }.count == 1)
        }
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func saveAndAdvanceFollowsOneSelectedThumbnailAndKeepsTheNextDraft(mode: ReviewMode) async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            if mode == .survey {
                await workspace.registerReviewMark(.tag(true), for: tab.captures, in: tab, mode: .grid)?.value
                tab.mode = .survey
                workspace.surveyHasFocus = true
                workspace.refreshSurvey(in: tab)
            }
            let photos = tab.results(in: mode)
            try #require(photos.count == 3)
            let first = photos[0], second = photos[1], third = photos[2]
            tab.choose(first.id, in: mode, gesture: .toggle)
            tab.inspect(third.id, in: mode)
            server.editFromDetails(.metadata(.caption), value: .text("First"), keys: [first.id], mode: mode)
            let next = workspace.metadataSaveAction(in: mode, displayed: first) {
                workspace.saveMetadata(first, advance: true, surfaceMode: mode)
            }
            try #require(next.isEnabled)
            await session.holdSaves(true)
            next.perform()
            #expect(tab.focused(in: mode)?.id == second.id && tab.selection == [second.id] && tab.anchor == second.id)
            #expect(server.readyForEditing([second.id]))
            server.changeCaption("First keystroke on B", keys: [second.id])
            await session.holdSaves(false)
            try await eventually { !server.busy }
            #expect(server.caption == "First keystroke on B" && server.draftTargets == [second.id])
            let a = try #require(server.rows[first.id])
            #expect(try await session.value(a.id).values.caption == "First")
            workspace.saveMetadata(second, advance: true, surfaceMode: mode, direction: -1)
            #expect(tab.focused(in: mode)?.id == first.id && tab.selection == [first.id])
            try await eventually { !server.busy }
            let b = try #require(server.rows[second.id])
            let c = try #require(server.rows[third.id])
            #expect(try await session.value(b.id).values.caption == "First keystroke on B")
            #expect(try await session.value(c.id).values.caption == nil)
            tab.selection = []
            let refreshed = try #require(tab.byID[first.id])
            workspace.saveMetadata(refreshed, advance: true, surfaceMode: mode)
            #expect(tab.selection.isEmpty && tab.focused(in: mode)?.id == second.id)
        }
    }

    @Test func saveAndAdvanceSkipsReferenceAndSavesAtTheEndWithoutWrapping() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 3 }
            let photos = tab.visible
            tab.mode = .compare
            workspace.surveyHasFocus = true
            tab.reference = photos[1].id
            tab.selection = Set(photos.map(\.id))
            tab.inspect(photos[0].id, in: .compare)
            workspace.saveMetadata(photos[0], advance: true, surfaceMode: .compare)
            #expect(tab.focused(in: .compare)?.id == photos[2].id)
            server.changeCaption("End", keys: [photos[2].id])
            workspace.saveMetadata(photos[2], advance: true, surfaceMode: .compare)
            try await eventually { !server.busy }
            #expect(tab.selection.count == 3 && tab.reference == photos[1].id && tab.focus == photos[2].id)
            let final = try #require(server.rows[photos[2].id])
            #expect(try await session.value(final.id).values.caption == "End")
            #expect(await session.saveCount == 1)
            #expect(!workspace.metadataSaveAction(in: .grid, advance: {}).isEnabled)
        }
    }

    @Test func advanceDuringAutosaveQueuesOnlyNewTypingAndNeverErasesTheNextCaption() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            try await eventually { server.fields.count == 3 }
            let photos = server.tab.visible
            await session.holdSaves(true)
            server.changeCaption("First version", keys: [photos[0].id])
            server.applyMetadata()
            server.changeCaption("Corrected", keys: [photos[0].id])
            workspace.saveMetadata(photos[0], advance: true, surfaceMode: .grid)
            #expect(server.value(for: .metadata(.caption), keys: [photos[0].id]) == .shared(.text("Corrected")))
            server.changeCaption("Second", keys: [photos[1].id])
            workspace.saveMetadata(photos[1], advance: true, surfaceMode: .grid)
            server.changeCaption("Third", keys: [photos[2].id])
            await session.holdSaves(false)
            try await eventually { !server.busy }
            #expect(server.caption == "Third" && server.tab.focus == photos[2].id)
            #expect(await session.saveCount == 3)
            for (photo, caption) in zip(photos, ["Corrected", "Second", nil]) {
                let row = try #require(server.rows[photo.id])
                #expect(try await session.value(row.id).values.caption == caption)
            }
        }
    }

    @Test func refusalAfterAdvanceKeepsBothTextsAndDoesNotChangeFocus() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let photos = server.tab.visible
            await session.refuseNextSave()
            server.changeCaption("Retain me", keys: [photos[0].id])
            workspace.saveMetadata(photos[0], advance: true, surfaceMode: .grid)
            server.changeCaption("Keep typing", keys: [photos[1].id])
            try await eventually { !server.busy }
            let failed = try #require(server.unfinishedEdits.first)
            #expect(failed.name == photos[0].filename && failed.text.contains("Retain me"))
            #expect(server.caption == "Keep typing" && server.tab.focus == photos[1].id)
            #expect(!server.draftBlocked && !workspace.leaveSlugServer())
            server.acknowledge()
            server.discardDraft()
            #expect(!workspace.leaveSlugServer())
            server.discardUnfinishedEdit(failed.id)
            #expect(workspace.leaveSlugServer())
            #expect(await session.saveCount == 1)
        }
    }

    @Test func aLostReplyAfterAdvanceRecoversWithoutResendingOrDroppingTheNextDraft() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let photos = server.tab.visible
            await session.dropNextReply()
            server.changeCaption("Sent once", keys: [photos[0].id])
            workspace.saveMetadata(photos[0], advance: true, surfaceMode: .grid)
            server.changeCaption("Unsent", keys: [photos[1].id])
            try await eventually { !server.busy }
            #expect(!server.connected && server.pending != nil && !workspace.leaveSlugServer())
            server.open([])
            try await eventually { server.connected && !server.loading && server.fields.count == 2 }
            #expect(server.pending == nil && server.undo.count == 1 && server.unfinishedEdits.isEmpty)
            #expect(server.caption == "Unsent" && !server.draftBlocked && server.draftTargets == [photos[1].id])
            #expect(await session.saveCount == 1)
        }
    }

    @Test func singlePhotoLabelUsesTheWorkerAndStaysOutOfBatchEdits() async throws {
        try await fixture(count: 2) { _, _, session, server in
            try await eventually { server.fields.count == 2 }
            let ids = server.tab.visible.map(\.id)
            let label = InspectorField.metadata(.label)
            server.edit(label, value: .text("Batch"), keys: ids, mode: .grid)
            #expect(!server.dirty)
            server.editFromDetails(label, value: .text("Client review"), keys: [ids[0]], mode: .grid)
            server.endMetadataEditing()
            try await eventually { !server.busy }
            let saved = try #require(server.rows[ids[0]])
            #expect(try await session.value(saved.id).values.label == "Client review")
            server.history(.undo)
            try await eventually { !server.busy }
            let restored = try #require(server.rows[ids[0]])
            #expect(try await session.value(restored.id).values.label == nil)
        }
    }
}

extension ServerSessionTests {
    @Test func remoteInspectorKeepsTheCaptionResponderDuringSaveAndNext() async throws {
        try await fixture(count: 2, seed: .init(caption: .set("First caption"))) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            var layout = InspectorLayout()
            layout.setExpanded(true, section: .metadata)
            workspace.preferences.inspectorLayout = layout
            let host = NSHostingController(rootView: MetadataInspector(workspace: workspace, tab: server.tab,
                surfaceMode: .grid).metadataTabNavigation(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 420, height: 760))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.makeKeyAndOrderFront(nil)
            workspace.windowRouter.register(window, as: .contactSheet)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            @MainActor func caption(in view: NSView) -> NSTextView? {
                if let text = view as? NSTextView, text.isEditable, text.string == "First caption" { return text }
                for child in view.subviews {
                    if let text = caption(in: child) { return text }
                }
                return nil
            }
            try await eventually { caption(in: host.view) != nil }
            let first = try #require(caption(in: host.view))
            try #require(window.makeFirstResponder(first))
            first.insertText(" edited", replacementRange: NSRange(location: first.string.utf16.count, length: 0))
            try await eventually { workspace.reviewCommandAction(.saveAndNext, surfaceMode: .grid).isEnabled && server.dirty }
            workspace.reviewCommandAction(.saveAndNext, surfaceMode: .grid).perform()
            try await eventually { server.tab.focus == server.tab.visible.last?.id && (window.firstResponder as? NSTextView)?.string == "" }
            let second = try #require(window.firstResponder as? NSTextView)
            second.insertText("Second", replacementRange: NSRange(location: 0, length: 0))
            try await eventually { !server.busy && server.caption == "Second" }
            workspace.reviewCommandAction(.saveAndPrevious, surfaceMode: .grid).perform()
            try await eventually { !server.busy && (window.firstResponder as? NSTextView)?.string == "First caption edited" }
            for (photo, caption) in zip(server.tab.visible, ["First caption edited", "Second"]) {
                let row = try #require(server.rows[photo.id])
                #expect(try await session.value(row.id).values.caption == caption)
            }
        }
    }

    @Test func pinnedServerPhotoInfoTracksTheSameValuesAsExpandedFields() async throws {
        let seed = XMPPatch(headline: .set("Boston Fish Pier"), iptc: [.city: .set(.text("Boston"))])
        try await fixture(count: 2, seed: seed) { _, workspace, _, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab
            let photo = try #require(tab.visible.first)
            let next = try #require(tab.visible.last)
            var layout = InspectorLayout()
            for field in layout.summaryFields { layout.setPinned(false, field: field) }
            for field in [InspectorField.metadata(.headline), .iptc(.city)] {
                layout.setShown(true, field: field, section: .photoInfo)
                layout.setPinned(true, field: field)
            }
            @MainActor func summary() -> String {
                let snapshot = InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .grid)
                return layout.summary(captureInfo: .empty, metadata: snapshot.photoInfoMetadata)
            }
            tab.selection = [photo.id]
            #expect(summary() == "Boston Fish Pier · Boston")
            server.edit(.metadata(.headline), value: .text("On the docks"), keys: [photo.id], mode: .grid)
            #expect(summary() == "On the docks · Boston")
            server.discardDraft()
            #expect(summary() == "Boston Fish Pier · Boston")
            tab.selection = [next.id]
            #expect(summary().isEmpty)
        }
    }

    @Test func serverValidationFollowsTheCheckedFieldsAndWindowTarget() async throws {
        try await fixture(count: 2) { _, workspace, _, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab
            let keys = tab.visible.map(\.id)
            tab.selection = Set(keys)
            server.edit(.metadata(.keywords), value: .text("\"unfinished"), keys: keys, mode: .grid)
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Check keyword quotes")
            #expect(!server.applyAction.isEnabled)
            tab.selection = [keys[0]]
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Finish the edit in the other selection.")
            tab.selection = Set(keys)
            server.draft.setChecked(false, for: .metadata(.keywords))
            #expect(workspace.reviewWarning(in: .contactSheet) == nil)
            server.discardDraft()
            server.writable = false
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Read-only")
        }
    }

    @Test func serverDetailsSeparatesMissingValuesFromPendingReadsAndDrafts() async throws {
        try await fixture(count: 2) { _, _, _, server in
            let keys = server.tab.visible.map(\.id)
            try #require(keys.count == 2)
            let caption = InspectorField.metadata(.caption)
            let blank = RemoteFields()
            let first = RemoteFields(values: .init(caption: "Filed"))
            server.fields = [keys[0]: blank]
            #expect(server.value(for: caption, keys: keys) == .loading)
            server.fields[keys[1]] = blank
            #expect(server.value(for: caption, keys: keys) == .empty)
            server.fields[keys[0]] = first
            #expect(server.value(for: caption, keys: keys) == .mixed)
            server.fields[keys[1]] = first
            #expect(server.value(for: caption, keys: keys) == .shared(.text("Filed")))
            server.changeCaption("Revised", keys: keys)
            server.fields[keys[1]] = blank
            #expect(server.value(for: caption, keys: keys) == .shared(.text("Revised")))
            server.discardDraft()
            #expect(server.value(for: caption, keys: keys) == .mixed)
        }
    }
}
