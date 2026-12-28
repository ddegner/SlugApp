import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func remoteClipboardCopiesCheckedCorrectionsAndPastesOnlyReviewedFields() async throws {
        let seed = XMPPatch(rating: .set(4), label: .set("Blue"), caption: .set("Original"), credit: .set("Agency"))
        try await fixture(count: 3, seed: seed) { _, workspace, session, server in
            try await eventually { server.fields.count == 3 }
            let tab = server.tab
            let photos = tab.visible
            let source = photos[0]
            let keys = photos.dropFirst().map(\.id)
            server.edit(.metadata(.caption), value: .text("Correction"), keys: [source.id], mode: .grid)
            server.edit(.metadata(.credit), value: .text("Omit"), keys: [source.id], mode: .grid)
            server.draft.setChecked(false, for: .metadata(.credit))
            let copy = workspace.reviewCommandAction(.copyMetadata, surfaceMode: .grid)
            try #require(copy.isEnabled)
            copy.perform()
            let clipboard = try #require(workspace.editorialClipboard)
            #expect(clipboard.snapshot.values.caption == "Correction")
            #expect(clipboard.snapshot.values.credit == "Agency")
            #expect(clipboard.snapshot.values.rating == nil && clipboard.snapshot.values.label == nil)
            server.discardDraft()

            tab.selection = Set(keys)
            workspace.preferences.metadataPasteFields = [.metadata(.caption)]
            let paste = workspace.reviewCommandAction(.pasteMetadata, surfaceMode: .grid)
            try #require(paste.isEnabled)
            paste.perform()
            try #require(server.draft.clipboard === clipboard)
            #expect(server.draft.checked == [.metadata(.caption)])
            #expect(server.value(for: .metadata(.credit), keys: keys) == .shared(.text("Agency")))
            #expect(!workspace.reviewCommandAction(.focusCaption, surfaceMode: .grid).isEnabled)
            #expect(await session.saveCount == 1)
            server.applyMetadata()
            try await eventually { !server.busy }
            #expect(!server.draft.isPaste && !server.dirty && server.undo.count == 1)
            for id in keys {
                let row = try #require(server.rows[id])
                let value = try await session.value(row.id).values
                #expect(value.caption == "Correction" && value.credit == nil && value.label == nil && value.rating == nil)
            }
            server.history(.undo)
            try await eventually { !server.busy && server.fields.count == 3 }
            for id in keys { #expect(server.fields[id]?.values.caption == nil) }
        }
    }

    @Test func remoteSinglePasteWaitsForApplyFollowsAMarkAndChecksTheTarget() async throws {
        try await fixture(count: 2, seed: .init(caption: .set("Paste me"))) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab, first = server.tab.visible[0], second = server.tab.visible[1]
            workspace.copyEditorialMetadata(from: first)
            tab.inspect(second.id, in: .grid)
            workspace.preferences.metadataPasteFields = [.metadata(.caption)]
            workspace.pasteEditorialMetadata()
            try #require(server.draft.isPaste)
            #expect(workspace.awaitingPasteFocus(in: .grid))
            #expect(!server.canSaveAndAdvance(second, in: .grid))
            server.editFromDetails(.metadata(.caption), value: .text("Reviewed"), keys: [second.id], mode: .grid)
            server.endMetadataEditing()
            #expect(!server.busy && server.dirty)
            #expect(workspace.selectionMetadataScopeChanges(in: tab, filenameQuery: first.filename))
            #expect(!workspace.selectionMetadataScopeChanges(in: tab, filenameQuery: second.filename))
            #expect(workspace.deferSelectionMetadataDeparture(in: tab.id) {})
            let departure = try #require(workspace.selectionMetadataState.departure)
            #expect(!departure.isSaving && !server.busy)
            workspace.resolveSelectionMetadataDeparture(departure, decision: .cancel)
            await session.holdSaves(true)
            let mark = workspace.registerReviewMark(.rating(3), for: [second], in: tab, mode: .grid)
            let apply = workspace.reviewCommandAction(.saveMetadata, surfaceMode: .grid)
            if mark != nil && apply.isEnabled { apply.perform() }
            await session.holdSaves(false)
            try #require(mark != nil && apply.isEnabled)
            try await eventually { !server.busy }
            let row = try #require(server.rows[second.id])
            let value = try await session.value(row.id)
            #expect(value.values.rating == 3 && value.values.caption == "Reviewed")
            #expect(!server.dirty && !server.draft.isPaste)
            #expect(await session.saveCount == 3)
        }
    }

    @Test func remoteCopyWorksReadOnlyAndAnEmptyPasteNeverFollowsFocus() async throws {
        try await fixture(count: 2, seed: .init(caption: .set("Source"))) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab, photos = server.tab.visible
            server.writable = false
            workspace.copyEditorialMetadata(from: photos[0])
            try #require(workspace.editorialClipboard?.snapshot.values.caption == "Source")
            #expect(!workspace.canPasteEditorialMetadata)
            server.writable = true
            workspace.preferences.metadataPasteFields = []
            let stale = workspace.pasteMetadataAction(in: .grid)
            tab.inspect(photos[1].id, in: .grid)
            stale.perform()
            #expect(!server.draft.isPaste)
            workspace.pasteEditorialMetadata()
            #expect(server.draft.isPaste && !server.dirty)
            tab.inspect(photos[0].id, in: .grid)
            workspace.loadFocusedMetadata()
            #expect(!server.draft.isPaste && server.draftTargets.isEmpty)
            #expect(await session.saveCount == 1)
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecar, .jpeg, .sidecarAndJPEG])
    func remotePastePreservesTheOrderedBylineAndUndo(policy: MetadataWritePolicy) async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab, photos = server.tab.visible
            let source = photos[0], target = photos[1]
            server.policy = policy
            let creator = InspectorField.metadata(.creator)
            workspace.preferences.metadataPasteFields = [creator]
            workspace.editorialClipboard = EditorialClipboard(sourceName: "Local.jpg",
                snapshot: EditorialMetadataSnapshot(values: XMPMetadata(), creators: ["One", "Two", "Three"]))
            workspace.pasteEditorialMetadata()
            try #require(server.draft.isPaste)
            server.editFromDetails(creator, value: .text("Edited"), keys: [source.id], mode: .grid)
            server.draft.acceptedHiddenChanges = workspace.hiddenChanges(for: server.draft)
            try #require(server.canApplyDraft)
            server.applyMetadata()
            try await eventually { !server.busy }
            let first = try #require(server.rows[source.id])
            let names = ["Edited", "Two", "Three"]
            #expect(try await session.value(first.id).creators == names)
            server.open([])
            try await eventually { server.connected && !server.loading && server.fields.count == 2 }
            let currentSource = try #require(tab.byID[source.id])
            workspace.copyEditorialMetadata(from: currentSource)
            #expect(workspace.editorialClipboard?.snapshot.creators == names)
            tab.inspect(target.id, in: .grid)
            workspace.pasteEditorialMetadata()
            server.draft.acceptedHiddenChanges = workspace.hiddenChanges(for: server.draft)
            try #require(server.canApplyDraft)
            server.applyMetadata()
            try await eventually { !server.busy }
            let second = try #require(server.rows[target.id])
            #expect(try await session.value(second.id).creators == names)
            server.history(.undo)
            try await eventually { !server.busy && server.fields.count == 2 }
            #expect(server.fields[target.id]?.creators == [])
            #expect(server.fields[source.id]?.creators == names)
        }
    }
}
