import Foundation
import os
import Testing
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
@Suite(.serialized)
struct MetadataCommitTests {
    @Test func retryKeepsTheOriginalFailedFieldsThroughUndoAndRedo() async throws {
        let gate = EmbeddingGate(failingCalls: [1, 2])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            let original = try Data(contentsOf: context.jpeg)
            let fields: Set<MetadataTemplateField> = [.common(.creator), .common(.caption)]
            try context.edit {
                $0.creator = "A. Photographer"
                $0.caption = "Final caption"
            }
            workspace.finishMetadataAutosave(for: photo.id)
            await workspace.metadataSaves.drainWrites()
            let sidecar = try Data(contentsOf: photo.sidecar)
            let pending = try #require(workspace.retryableInspectorWrite(for: try context.current()))
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let failed = workspace.marksStore.entry(for: photo.id).failedWrites
            #expect(failed.count == 1 && failed[context.jpeg]?.fields == fields)
            #expect(failed[context.jpeg]?.sidecarEdits == Dictionary(uniqueKeysWithValues: fields.map { ($0, pending.id) }))
            #expect(try Data(contentsOf: context.jpeg) == original)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)

            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let repaired = try Data(contentsOf: context.jpeg)
            let saved = try await workspace.metadata.readEmbedded(context.jpeg)
            try #require(saved.creator == "A. Photographer" && saved.caption == "Final caption")
            #expect(!workspace.marksStore.hasFailedWrite(for: photo.id))
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: context.jpeg) == original)
            #expect(workspace.marksStore.entry(for: photo.id).failedWrites == failed)
            #expect(workspace.retryableInspectorWrite(for: try context.current())?.id == pending.id)
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: context.jpeg) == repaired)
            #expect(try Data(contentsOf: photo.sidecar) == sidecar)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            #expect(gate.calls == 3)
        }
    }

    @Test(arguments: [false, true])
    func auditReturningToPartialSaveRestoresUnresolvedJPEG(undoRepair: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let id = context.photo.id
            let original = try Data(contentsOf: context.jpeg)
            try context.edit {
                $0.caption = "Client caption"
                $0.creator = "A. Photographer"
            }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let pending = try #require(workspace.retryableInspectorWrite(for: try context.current()))
            let sidecar = try Data(contentsOf: context.photo.sidecar)
            try #require(try field("description", in: context.photo.sidecar) == "Client caption")
            try #require(try Data(contentsOf: context.jpeg) == original)
            try #require(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            if undoRepair {
                try context.command(.saveMetadata)
                await workspace.metadataSaves.drainWrites()
                try #require(try field("description", in: context.jpeg) == "Client caption")
                try #require(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
            } else {
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
                try #require(!FileManager.default.fileExists(atPath: context.photo.sidecar.path))
                try #require(!workspace.marksStore.hasFailedWrite(for: id))
                workspace.runReviewHistory(.redo)
                await workspace.reviewUndoTask?.value
            }
            try #require(try Data(contentsOf: context.photo.sidecar) == sidecar)
            try #require(try Data(contentsOf: context.jpeg) == original)
            #expect(gate.calls == (undoRepair ? 2 : 1))
            #expect(workspace.marksStore.entry(for: id).failedFields == [.common(.caption), .common(.creator)])
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            #expect(workspace.retryableInspectorWrite(for: try context.current())?.id == pending.id)
            workspace.runReviewHistory(undoRepair ? .redo : .undo)
            await workspace.reviewUndoTask?.value
            #expect(!workspace.marksStore.hasFailedWrite(for: id))
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            #expect(gate.calls == (undoRepair ? 2 : 1))

            workspace.runReviewHistory(undoRepair ? .undo : .redo)
            await workspace.reviewUndoTask?.value
            try context.command(.saveMetadata)
            let retry = try #require(workspace.metadataSaves.acceptedEdits.first)
            await retry.task?.value
            #expect(retry.result?.outcomes.flatMap(\.files).map(\.url) == [context.jpeg])
            let saved = try await workspace.metadata.readEmbedded(context.jpeg)
            #expect(saved.caption == "Client caption" && saved.creator == "A. Photographer")
            #expect(try Data(contentsOf: context.photo.sidecar) == sidecar)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
            #expect(gate.calls == (undoRepair ? 3 : 2))
        }
    }

    @Test func undoingALaterRatingRestoresTheRetryOnlyForConfirmedFiles() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            try context.edit { $0.caption = "Client caption" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let pending = try #require(workspace.retryableInspectorWrite(for: try context.current()))
            try context.command(.rate3)
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.retryableInspectorWrite(for: try context.current()) == nil)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.retryableInspectorWrite(for: try context.current())?.id == pending.id)

            workspace.marksStore.recordWrite(XMPPatch(credit: .set("Agency")), for: context.photo.id,
                                             files: [(context.jpeg, .uncertain)])
            for direction in [ReviewHistoryDirection.redo, .undo] {
                workspace.runReviewHistory(direction)
                await workspace.reviewUndoTask?.value
                #expect(workspace.retryableInspectorWrite(for: try context.current()) == nil)
            }
            let issue = workspace.marksStore.entry(for: context.photo.id).failedWrites[context.jpeg]
            #expect(issue?.publicationUncertain == true)
            #expect(issue?.fields == [.common(.caption), .common(.credit)])
            #expect(gate.calls == 2)
        }
    }

    @Test func auditFailedDiscardedPasteDoesNotAuthorizeNextClear() async throws {
        let gate = EmbeddingGate(failingCalls: [2])
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            let copyright = InspectorField.metadata(.copyright)
            let caption = InspectorField.metadata(.caption)
            try context.edit { $0.copyright = "Existing rights" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "Copied caption"), creators: [])
            workspace.editorialClipboard = EditorialClipboard(sourceName: "Example.jpg", snapshot: snapshot)
            workspace.rememberMetadataPasteFields([caption])
            workspace.pasteEditorialMetadata(surface: .grid)
            let paste = try #require(workspace.editorialPastes[photo.id]?.draft)
            try #require(paste.checked == [caption])
            paste.setChecked(true, for: copyright)
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(photo.sidecar).metadata
            try #require(gate.calls == 2 && saved.copyright == "Existing rights" && saved.caption == nil)
            try #require(workspace.marksStore.hasFailedWrite(for: photo.id))
            workspace.discardEditorialPaste(for: try context.current())
            context.tab.choose(context.other.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.pasteEditorialMetadata(surface: .grid)
            let next = try #require(workspace.editorialPastes[context.other.id]?.draft)
            #expect(workspace.preferences.metadataPasteFields == [caption])
            #expect(next.checked == [caption])
            #expect(next.patch.copyright == .unchanged)
            workspace.discardEditorialPaste(for: context.other)

            // Revisit the photo that still has rights. Apply the default checks from this same copy.
            context.tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.pasteEditorialMetadata(surface: .grid)
            try #require(workspace.editorialPastes[photo.id] != nil)
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let final = try await workspace.metadata.read(photo.sidecar).metadata
            try #require(final.caption == "Copied caption")
            #expect(final.copyright == "Existing rights")
        }
    }

    @Test func ratingDoesNotResolveFailedCreatorPaste() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let id = context.photo.id
            let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(), creators: ["A. Photographer"])
            workspace.editorialClipboard = EditorialClipboard(sourceName: "Example.jpg", snapshot: snapshot)
            workspace.pasteEditorialMetadata(surface: .grid)
            let paste = try #require(workspace.editorialPastes[id]?.draft)
            paste.setChecked(true, for: .metadata(.creator))
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let xmp = try await workspace.metadata.read(context.photo.sidecar).metadata
            let jpeg = try await workspace.metadata.readEmbedded(context.jpeg)
            try #require(xmp.creator == "A. Photographer" && jpeg.creator == nil)
            try #require(workspace.marksStore.hasFailedWrite(for: id))
            workspace.discardEditorialPaste(for: try context.current())
            let rating = try #require(workspace.rate(4, surfaceMode: .grid))
            await rating.value
            let after = try await workspace.metadata.readEmbedded(context.jpeg)
            try #require(after.rating == 4 && after.creator == nil)
            let current = try context.current()
            #expect(workspace.marksStore.entry(for: id).failedFields == [.common(.creator)])
            #expect(workspace.deliveryHandoffBlock(for: current) != nil)
            let repair = try #require(workspace.embeddingRequest(in: .jpeg))
            try await #require(workspace.embedMetadata(repair)).value
            let repaired = try await workspace.metadata.readEmbedded(context.jpeg)
            #expect(repaired.creator == "A. Photographer" && repaired.rating == 4)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
        }
    }

    @Test func unrelatedRatingCannotResolveAFailedEmbedSavedMetadata() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            workspace.preferences.metadataWriteMode = .sidecar
            try context.edit { $0.caption = "Embed this" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let request = try #require(workspace.embeddingRequest(in: .jpeg))
            try await #require(workspace.embedMetadata(request)).value
            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            try await #require(workspace.rate(4, surfaceMode: .grid)).value
            let image = try await workspace.metadata.readEmbedded(context.jpeg)
            try #require(image.rating == 4 && image.caption == nil)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            let repair = try #require(workspace.embeddingRequest(in: .jpeg))
            try await #require(workspace.embedMetadata(repair)).value
            #expect(try await workspace.metadata.readEmbedded(context.jpeg).caption == "Embed this")
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
        }
    }

    enum Destination: String, CaseIterable, Sendable {
        case standaloneJPEG, sidecarOnly, rawPlusJPEG
    }

    // One clean control for each destination. No injected errors.
    @Test(arguments: Destination.allCases)
    func ordinaryEditsSaveOnQuit(_ destination: Destination) async throws {
        try await withPhotos(destination) { context in
            try context.edit { $0.caption = "First caption" }
            try context.edit { $0.caption = "Final caption" }
            try #require(await context.quit())
            for file in context.outputs {
                #expect(try field("description", in: file) == "Final caption")
            }
        }
    }

    @Test(arguments: Destination.allCases)
    func saveAndNextAfterRepeatedCaption(_ destination: Destination) async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withPhotos(destination, gate: gate, pauseSidecar: true) { context in
            let workspace = context.workspace
            let id = context.photo.id
            // Three distinct Save commands. The first and third have the same value.
            for text in ["A", "AB", "A"] {
                try context.edit { $0.caption = text }
                try context.command(.saveMetadata)
            }
            try await gate.wait(for: 1)
            gate.resume()
            try await gate.wait(for: 2)
            gate.resume()
            try await gate.wait(for: 3)
            try #require(workspace.drafts[id]?.value.caption == "A")
            try context.edit { $0.caption = "AB" }
            try #require(workspace.drafts[id]?.value.caption == "AB")
            try context.saveAndNext()
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            try #require(await context.quit())
            let restored = testWorkspace(supportDirectory: context.support).drafts[id]
            let scheduled = workspace.hasScheduledMetadataAutosave(for: try context.current())
            for file in context.outputs {
                let disk = try field("description", in: file)
                #expect(disk == "AB")
            }
            #expect(restored == nil)
            #expect(!scheduled)
        }
    }

    @Test func saveAndNextCanAdvanceWhileTheJPEGIsStillBeingWritten() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            try context.edit { $0.caption = "In progress" }
            try context.command(.saveMetadata)
            try await gate.wait(for: 1)
            try #require(try field("description", in: context.photo.sidecar) == "In progress")
            try #require(try field("description", in: context.jpeg) == nil)
            let workspace = context.workspace
            try context.saveAndNext()
            #expect(workspace.metadataSaves.acceptedEdits.count == 1)
            gate.resume()
            try #require(await context.quit())
            for file in context.outputs { #expect(try field("description", in: file) == "In progress") }
            #expect(gate.calls == 1)
        }
    }

    @Test(arguments: Destination.allCases, [true, false])
    func correctingOnlyTheCaptionPreservesTheLastMark(_ destination: Destination, tag: Bool) async throws {
        let gate = EmbeddingGate(pauses: 2)
        try await withPhotos(destination, gate: gate, pauseSidecar: true) { context in
            let workspace = context.workspace
            try context.command(tag ? .tag : .colorRed)
            try await gate.wait(for: 1)
            try context.edit { $0.caption = "First" }
            try context.command(.saveMetadata)
            try context.command(tag ? .untag : .colorBlue)
            gate.resume()
            try await gate.wait(for: 2)
            try context.edit { $0.caption = "Second" }
            try context.command(.saveMetadata)
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            try #require(await context.quit())
            #expect(workspace.drafts[context.photo.id]?.isDirty != true)
            for file in context.outputs {
                let caption = try field("description", in: file)
                let mark = try field(tag ? "Tagged" : "Label", in: file)
                #expect(caption == "Second")
                #expect(mark == (tag ? "False" : "Blue"))
            }
        }
    }

    @Test(arguments: [false, true])
    func explicitTagReachesJPEGWhenSidecarAlreadyTagged(afterFailure: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: afterFailure ? [1] : [])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            workspace.preferences.metadataWriteMode = afterFailure ? .sidecarAndJPEG : .sidecar
            try context.command(.tag)
            await workspace.metadataSaves.drainWrites()
            try #require(try field("Tagged", in: context.photo.sidecar) == "True")
            try #require(try field("Tagged", in: context.jpeg) == nil)
            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            try context.command(.tag)
            await workspace.metadataSaves.drainWrites()
            for file in context.outputs { #expect(try field("Tagged", in: file) == "True") }
            #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
            #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
            #expect(workspace.retryableInspectorWrite(for: context.photo) == nil)
        }
    }

    @Test func localTagAloneDoesNotSatisfyExplicitTag() async throws {
        try await withPhotos(.rawPlusJPEG) { context in
            let workspace = context.workspace
            workspace.marksStore.setLocalMark(LocalMark(picked: true), for: context.photo.id)
            try context.command(.tag)
            await workspace.metadataSaves.drainWrites()
            for file in context.outputs {
                #expect(try field("Tagged", in: file) == "True")
            }
        }
    }

    @Test func acceptingLostReviewStateStillRequiresASeparateMetadataDecision() async throws {
        try await withPhotos(.sidecarOnly) { context in
            let workspace = context.workspace
            workspace.updateMetadata(context.photo) { $0.caption = "Still editing" }
            let blocked = context.support.appending(path: "Workspace.json")
            let manager = FileManager.default
            if manager.fileExists(atPath: blocked.path) { try manager.removeItem(at: blocked) }
            try manager.createDirectory(at: blocked, withIntermediateDirectories: true)
            try Data([1]).write(to: blocked.appending(path: "Keep"))
            workspace.saved.renamePrefix = "Unsaved_"
            workspace.saveWorkspace()
            var prompts: [String] = []
            let quit = await workspace.prepareToQuit { prompt in
                switch prompt {
                case .unsavedReviewState:
                    prompts.append("state")
                    return true
                case .unsavedMetadata(let message):
                    #expect(message.contains(context.photo.filename))
                    prompts.append("photo")
                    return false
                default:
                    Issue.record("Unexpected quit prompt")
                    return false
                }
            }.value
            #expect(!quit && !workspace.isQuitting)
            #expect(prompts == ["state", "photo"])
            #expect(workspace.drafts[context.photo.id]?.value.caption == "Still editing")
            #expect(!manager.fileExists(atPath: context.photo.sidecar.path))
        }
    }

    @Test func failedRatingDoesNotDisableLaterCaptionAutosave() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            let id = context.photo.id
            try context.command(.rate3)
            await workspace.metadataSaves.drainWrites()
            let failed = workspace.marksStore.hasFailedWrite(for: id)
            try #require(failed)
            try context.edit { $0.caption = "New caption" }
            try #require(workspace.drafts[id]?.value.caption == "New caption")
            workspace.select(context.other.id)
            var warnings: [String] = []
            let stay = await workspace.prepareToQuit { prompt in
                guard case .unsavedMetadata(let message) = prompt else { return false }
                warnings.append(message)
                return false
            }.value
            #expect(!stay && !workspace.isQuitting)
            #expect(warnings.count == 1)
            let writes = gate.calls
            let quit = await workspace.prepareToQuit { prompt in
                guard case .unsavedMetadata(let message) = prompt else { return false }
                warnings.append(message)
                return true
            }.value
            #expect(quit && warnings.count == 2)
            #expect(gate.calls == writes)
            let restored = testWorkspace(supportDirectory: context.support).drafts[id]
            let caption = try field("description", in: context.photo.sidecar)
            #expect(restored == nil)
            #expect(caption == "New caption")
            #expect(workspace.marksStore.entry(for: id).failedFields == [.rating])
            #expect(try field("Rating", in: context.photo.sidecar) == nil)
        }
    }

    @Test func earlierJPEGFailureDoesNotCancelUnrelatedCredit() async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let id = context.photo.id
            try context.edit { $0.caption = "First" }
            try context.command(.saveMetadata)
            try await gate.wait(for: 1)
            try context.edit { $0.credit = "New credit" }
            try #require(workspace.drafts[id]?.value.credit == "New credit")
            try #require(workspace.hasScheduledMetadataAutosave(for: try context.current()))
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            workspace.select(context.other.id)
            var warnings: [String] = []
            let stay = await workspace.prepareToQuit { prompt in
                guard case .unsavedMetadata(let message) = prompt else { return false }
                warnings.append(message)
                return false
            }.value
            #expect(!stay && !workspace.isQuitting)
            #expect(warnings.count == 1)
            let writes = gate.calls
            let quit = await workspace.prepareToQuit { prompt in
                guard case .unsavedMetadata(let message) = prompt else { return false }
                warnings.append(message)
                return true
            }.value
            #expect(quit && warnings.count == 2)
            #expect(gate.calls == writes)
            let restored = testWorkspace(supportDirectory: context.support).drafts[id]
            #expect(restored == nil)
            #expect(workspace.marksStore.entry(for: id).failedFields == [.common(.caption)])
            #expect(try field("description", in: context.photo.sidecar) == "First")
            #expect(try field("description", in: context.jpeg) == nil)
            for file in context.outputs {
                #expect(try field("Credit", in: file) == "New credit")
            }
        }
    }

    @Test func applyingPasteClosesImmediatelyAndReopeningRetriesOnlyTheFailedFile() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "New caption"), creators: [])
            workspace.editorialClipboard = EditorialClipboard(sourceName: "Example.jpg", snapshot: snapshot)
            workspace.pasteEditorialMetadata(surface: .grid)
            let paste = try #require(workspace.editorialPastes[context.photo.id]?.draft)
            paste.setChecked(true, for: .metadata(.caption))
            workspace.close(context.tab)
            let departure = try #require(workspace.selectionMetadataState.departure)
            let enabled = workspace.departureApplyAction(departure).isEnabled
            try #require(enabled)
            workspace.resolveSelectionMetadataDeparture(departure, decision: .save)
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(workspace.activeTab !== context.tab)
            await workspace.metadataSaves.drainWrites()
            #expect(try field("description", in: context.photo.sidecar) == "New caption")
            #expect(try field("description", in: context.jpeg) == nil)
            #expect(workspace.hasPendingEditorialPaste(for: context.photo.id))
            let saved = try Data(contentsOf: context.photo.sidecar)

            workspace.addTab(context.tab.lease, recordsBrowserVisit: false)
            let reopened = try #require(workspace.activeTab)
            try await waitUntil { reopened.byID[context.photo.id] != nil }
            reopened.choose(context.photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.editorialPastes[context.photo.id]?.draft === paste)
            workspace.close(reopened)
            let retry = try #require(workspace.selectionMetadataState.departure)
            try #require(workspace.departureApplyAction(retry).isEnabled)
            workspace.resolveSelectionMetadataDeparture(retry, decision: .save)
            #expect(workspace.activeTab !== reopened)
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.hasPendingEditorialPaste(for: context.photo.id))
            #expect(try Data(contentsOf: context.photo.sidecar) == saved)
            #expect(try field("description", in: context.jpeg) == "New caption")
            #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
            #expect(workspace.retryableInspectorWrite(for: context.photo) == nil)
        }
    }

    @Test(arguments: [Destination.rawPlusJPEG, .standaloneJPEG])
    func previewDoesNotReceiveAnImageThatFailedToSave(_ destination: Destination) async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: [1])
        try await withPhotos(destination, gate: gate) { context in
            let workspace = context.workspace
            try context.edit { $0.caption = "For delivery" }
            try context.command(.saveMetadata)
            try await gate.wait(for: 1)
            let original = try Data(contentsOf: context.jpeg)
            var opened: [URL] = []
            @MainActor func open() throws -> Task<Void, Never> {
                let photo = try context.current()
                let open = workspace.openPhotosInPreview([photo], lease: context.tab.lease,
                                                         application: context.tab.lease.url) { urls, _, _ in
                    opened = urls
                    let caption = try field("description", in: urls[0])
                    #expect(caption == "For delivery")
                }
                return try #require(open)
            }
            let task = try open()
            gate.resume()
            await task.value
            #expect(opened.isEmpty)
            #expect(try Data(contentsOf: context.jpeg) == original)
            #expect(try field("description", in: context.jpeg) == nil)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            try await open().value
            #expect(opened.isEmpty)
            if destination == .rawPlusJPEG {
                let sidecar = try Data(contentsOf: context.photo.sidecar)
                #expect(try field("description", in: context.photo.sidecar) == "For delivery")
                try context.command(.saveMetadata)
                await workspace.metadataSaves.drainWrites()
                #expect(try Data(contentsOf: context.photo.sidecar) == sidecar)
                #expect(try field("description", in: context.jpeg) == "For delivery")
                try await open().value
                #expect(opened == [context.jpeg])
                #expect(workspace.deliveryHandoffBlock(for: try context.current()) == nil)
                #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
                #expect(workspace.retryableInspectorWrite(for: context.photo) == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func explicitSaveRepairsOnlyTheMissingImageAfterMarkOrPaste(paste: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let w = context.workspace
            if paste {
                w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
                    snapshot: .init(values: XMPMetadata(caption: "New caption"), creators: []))
                w.rememberMetadataPasteFields([.metadata(.caption)])
                try context.command(.pasteMetadata)
                try context.command(.saveMetadata)
            } else {
                try context.command(.rate3)
            }
            await w.metadataSaves.drainWrites()
            let current = try context.current()
            let sidecar = try Data(contentsOf: current.sidecar)
            let key = paste ? "description" : "Rating"
            let expected = paste ? "New caption" : "3"
            try #require(try field(key, in: current.sidecar) == expected)
            try #require(try field(key, in: context.jpeg) == nil)
            if paste {
                try #require(w.editorialPastes[current.id] != nil)
                w.discardEditorialPaste(for: current)
                await w.focusedMetadataTask?.value
            }
            try #require(w.retryableInspectorWrite(for: current) != nil)
            try context.command(.saveMetadata)
            await w.metadataSaves.drainWrites()
            #expect(try Data(contentsOf: current.sidecar) == sidecar)
            #expect(try field(key, in: context.jpeg) == expected)
            #expect(!w.marksStore.hasFailedWrite(for: current.id))
            #expect(gate.calls == 2)
        }
    }

    @Test func explicitSaveRetriesOnlyTheCurrentCaptionAfterTwoJPEGFailures() async throws {
        let gate = EmbeddingGate(failingCalls: [1, 2])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            for caption in ["Original", "Correction"] {
                try context.edit { $0.caption = caption }
                try context.command(.saveMetadata)
                await workspace.metadataSaves.drainWrites()
                try #require(try field("description", in: context.photo.sidecar) == caption)
                try #require(try field("description", in: context.jpeg) == nil)
            }
            let sidecar = try Data(contentsOf: context.photo.sidecar)
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            #expect(try Data(contentsOf: context.photo.sidecar) == sidecar)
            #expect(try field("description", in: context.jpeg) == "Correction")
            #expect(gate.calls == 3)
            #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
            #expect(workspace.retryableInspectorWrite(for: context.photo) == nil)
        }
    }

    @Test func sessionRetainsAClearWhileTheOriginalSaveIsPending() async throws {
        let gate = EmbeddingGate(pauses: 2)
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            try context.edit { $0.caption = "Temporary" }
            try context.command(.saveMetadata)
            try await gate.wait(for: 1)
            try context.edit { $0.caption = nil }
            try context.command(.saveMetadata)
            let draft = try #require(workspace.drafts[context.photo.id])
            #expect(draft.value.caption == nil)
            #expect(workspace.draftStore.session(for: context.photo.id).owns(.metadata(.caption)))
            #expect(workspace.metadataSaves.acceptedEdits.count == 2)
            gate.resume()
            try await gate.wait(for: 2)
            #expect(try field("description", in: context.photo.sidecar) == "Temporary")
            gate.resume()
            try #require(await context.quit())
            #expect(try (field("description", in: context.photo.sidecar) ?? "").isEmpty)
            #expect(testWorkspace(supportDirectory: context.support).drafts[context.photo.id] == nil)
        }
    }

    @Test(arguments: [false, true])
    func explicitRetryProtectsReplacedFiles(replaceImage: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            try context.edit { $0.caption = "Unfinished" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            try #require(try field("description", in: context.photo.sidecar) == "Unfinished")
            let replace = replaceImage ? context.jpeg : context.photo.sidecar
            try Data(contentsOf: replace).write(to: replace, options: .atomic)
            let before = try context.outputs.map { try Data(contentsOf: $0) }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            #expect(try context.outputs.map { try Data(contentsOf: $0) } == before)
            #expect(workspace.retryableInspectorWrite(for: try context.current()) == nil)
            #expect(try field("description", in: context.jpeg) == nil)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            #expect(gate.calls == 1)
        }
    }

    @Test func sidecarOnlyCorrectionCannotClearAFailedJPEG() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            try context.command(.tag)
            await workspace.metadataSaves.drainWrites()
            workspace.preferences.metadataWriteMode = .sidecar
            try context.command(.tag)
            await workspace.metadataSaves.drainWrites()
            #expect(try field("Tagged", in: context.photo.sidecar) == "True")
            #expect(try field("Tagged", in: context.jpeg) == nil)
            #expect(workspace.deliveryHandoffBlock(for: try context.current()) != nil)
            #expect(gate.calls == 1)
        }
    }

    @Test func partialSaveUndoesOnlyThePublishedSidecar() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let original = try Data(contentsOf: context.jpeg)
            try context.edit { $0.caption = "Sidecar only" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            try #require(try field("description", in: context.photo.sidecar) == "Sidecar only")
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: context.photo.sidecar.path))
            #expect(try Data(contentsOf: context.jpeg) == original)
            #expect(!workspace.marksStore.hasFailedWrite(for: context.photo.id))
            #expect(workspace.retryableInspectorWrite(for: context.photo) == nil)
            #expect(gate.calls == 1)
        }
    }

    @Test(arguments: Destination.allCases)
    func intentionalClearSurvivesAnEarlierColorChange(_ destination: Destination) async throws {
        let gate = EmbeddingGate(pauses: 2)
        try await withPhotos(destination, gate: gate, pauseSidecar: true) { context in
            try context.command(.colorBlue)
            try await gate.wait(for: 1)
            gate.resume()
            await context.workspace.metadataSaves.drainWrites()
            for file in context.outputs { try #require(try field("Label", in: file) == "Blue") }
            try context.command(.colorRed)
            try await gate.wait(for: 2)
            try context.edit { $0.label = nil }
            try context.command(.saveMetadata)
            gate.resume()
            try #require(await context.quit())
            for file in context.outputs {
                #expect(try (field("Label", in: file) ?? "").isEmpty)
            }
        }
    }

    @Test func previewIgnoresASidecarOnlySave() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            let original = try Data(contentsOf: context.jpeg)
            try context.edit { $0.caption = "Sidecar" }
            try context.command(.saveMetadata)
            try await gate.wait(for: 1)
            var opened: [URL] = []
            let open = workspace.openPhotosInPreview([try context.current()], lease: context.tab.lease,
                                                     application: context.tab.lease.url) { urls, _, _ in opened = urls }
            try await #require(open).value
            #expect(opened == [context.jpeg])
            #expect(try Data(contentsOf: context.jpeg) == original)
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            #expect(try field("description", in: context.photo.sidecar) == "Sidecar")
        }
    }

    @Test(arguments: [false, true])
    func chainedToggleTagAfterFirstFailureLeavesPhotoUntagged(interveningRating: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            workspace.preferences.autoAdvance = false
            let photo = context.photo
            try context.command(.toggleTag)
            let firstAction = try #require(workspace.reviewUndoHistory.next(.undo))
            if interveningRating {
                try context.command(.rate4)
            }
            try context.command(.toggleTag)
            let secondAction = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(secondAction !== firstAction)
            await workspace.metadataSaves.drainWrites()
            #expect(gate.calls == (interveningRating ? 3 : 2))
            let reader = XMPStore()
            let marks = try await reader.readReviewMarks(for: [try context.current()],
                                                         readOrder: workspace.preferences.metadataReadOrder).first ?? nil
            #expect(marks?.tagged == false)
            #expect(try field("Tagged", in: photo.sidecar) == "False")
            #expect(!workspace.marksStore.entry(for: photo.id).displayedTag)
            if interveningRating {
                #expect(try field("Rating", in: photo.sidecar) == "4")
                #expect(workspace.ratings[photo.id] == 4)
            }
            #expect(firstAction.settled && secondAction.settled)
            #expect(workspace.reviewUndoHistory.next(.undo) === secondAction)
        }
    }

    @Test(arguments: [false, true])
    func chainedToggleTagOnUnreadTaggedJPEGPreservesTag(failFirst: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: failFirst ? [1] : [])
        try await withPhotos(.standaloneJPEG, gate: gate) { context in
            let workspace = context.workspace
            workspace.preferences.autoAdvance = false
            let photo = context.photo
            // Write Tagged=True directly to the JPEG and clear any cached tag read so it is genuinely unread.
            let direct = XMPStore()
            let existing = try await direct.readJPEG(photo.primary)
            _ = try await direct.embedJPEG(ReviewMarkValue.tag(true).patch, in: photo.primary, expected: existing.version)
            let refreshed = try await scanTestCaptures(in: context.tab.lease.url)
            context.tab.replaceCaptures(refreshed, complete: true, marks: [:], ratings: [:])
            let unread = try context.current()
            workspace.marksStore.setPortableTag(nil, for: unread.id, version: nil)
            try #require(!workspace.marksStore.entry(for: unread.id).displayedTag)
            context.tab.choose(unread.id, extending: false, toggling: false)

            try context.command(.toggleTag)
            let firstAction = try #require(workspace.reviewUndoHistory.next(.undo))
            try context.command(.toggleTag)
            let secondAction = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(secondAction !== firstAction)
            await workspace.metadataSaves.drainWrites()
            let saved = try await direct.readReviewMarks(for: [try context.current()],
                                                         readOrder: workspace.preferences.metadataReadOrder).first ?? nil
            #expect(saved?.tagged == true)
            #expect(try field("Tagged", in: context.jpeg) == "True")
            #expect(workspace.marksStore.entry(for: unread.id).displayedTag)
        }
    }

    @Test(arguments: [false, true])
    func chainedToggleTagAcrossMixedOverlappingGroupsAndExplicitCommands(thirdTagged: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withMetadataFrames(count: 3, paired: false, writer: XMPStore(),
                                     sidecars: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, _ in
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataWriteMode = .sidecar
            let direct = XMPStore()
            let a = frames[0], b = frames[1], c = frames[2]
            _ = try await direct.apply(ReviewMarkValue.tag(true).patch, to: a.sidecar, expected: .missing, sourceFiles: [a.primary])
            if thirdTagged {
                _ = try await direct.apply(ReviewMarkValue.tag(true).patch, to: c.sidecar, expected: .missing, sourceFiles: [c.primary])
            }
            let refreshed = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(refreshed, complete: true, marks: [:], ratings: [:])
            let curA = try #require(tab.byID[a.id])
            let curB = try #require(tab.byID[b.id])
            let curC = try #require(tab.byID[c.id])

            // Group 1: [A(tagged), B(untagged)] -> resolves to tag(true), fails on first sidecar publish.
            tab.selection = [curA.id, curB.id]
            tab.focus = curA.id
            let first = try #require(workspace.registerReviewMark(nil, for: [curA, curB], in: tab, mode: .grid))
            // Group 2: [B, C] overlapping on B -> B's earlier accepted intent is true; C's disk value decides!
            tab.selection = [curB.id, curC.id]
            tab.focus = curB.id
            let second = try #require(workspace.registerReviewMark(nil, for: [curB, curC], in: tab, mode: .grid))
            await first.value
            await second.value
            await workspace.metadataSaves.drainWrites()

            let expected = !thirdTagged
            let bMarks = try await direct.readReviewMarks(for: [try #require(tab.byID[curB.id])], readOrder: .default).first ?? nil
            let cMarks = try await direct.readReviewMarks(for: [try #require(tab.byID[curC.id])], readOrder: .default).first ?? nil
            #expect(bMarks?.tagged == expected)
            #expect(cMarks?.tagged == expected)

            // Explicit Tag followed immediately by Toggle Tag on B (even if explicit fails) -> toggles to untagged.
            let failExplicit = EmbeddingGate(failingCalls: [1])
            try await withPhotos(.sidecarOnly, gate: failExplicit) { ctx in
                ctx.workspace.preferences.autoAdvance = false
                try ctx.command(.tag)
                try ctx.command(.toggleTag)
                await ctx.workspace.metadataSaves.drainWrites()
                let marks = try await direct.readReviewMarks(for: [try ctx.current()], readOrder: .default).first ?? nil
                #expect(marks?.tagged == false)
                #expect(!ctx.workspace.marksStore.entry(for: ctx.photo.id).displayedTag)
            }
        }
    }

    @Test(arguments: [false, true])
    func partialRatingFailureUnderJPEGFirstReadOrderMatchesNormalReader(jpegHasInitialRating: Bool) async throws {
        let gate = EmbeddingGate(failingCalls: jpegHasInitialRating ? [2] : [1])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataReadOrder = .jpegSidecarRAW
            if jpegHasInitialRating {
                try context.command(.rate2)
                await workspace.metadataSaves.drainWrites()
                try #require(try field("Rating", in: context.jpeg) == "2")
                try #require(try field("Rating", in: photo.sidecar) == "2")
                try #require(workspace.ratings[photo.id] == 2)
            }

            try context.command(.rate5)
            await workspace.metadataSaves.drainWrites()

            let current = try context.current()
            let normalMarks = try await XMPStore().readReviewMarks(for: [current], readOrder: .jpegSidecarRAW).first ?? nil
            let expectedAfterFailure = jpegHasInitialRating ? 2 : 5
            try #require(try field("Rating", in: photo.sidecar) == "5")
            try #require(try field("Rating", in: context.jpeg) == (jpegHasInitialRating ? "2" : nil))
            #expect(normalMarks?.rating == expectedAfterFailure)
            #expect(workspace.ratings[photo.id] == expectedAfterFailure)
            #expect(workspace.marksStore.entry(for: photo.id).displayedRating == expectedAfterFailure)
            #expect(workspace.marksStore.entry(for: photo.id).rating == expectedAfterFailure)
            #expect(workspace.retryableInspectorWrite(for: current) != nil)

            // Explicit Save repairs the failed JPEG and updates display to 5.
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            #expect(try field("Rating", in: context.jpeg) == "5")
            #expect(try field("Rating", in: photo.sidecar) == "5")
            #expect(workspace.ratings[photo.id] == 5)
            #expect(!workspace.marksStore.hasFailedWrite(for: photo.id))

            // Undo repair returns JPEG to its prior state and display matches the normal reader.
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try field("Rating", in: context.jpeg) == (jpegHasInitialRating ? "2" : nil))
            #expect(try field("Rating", in: photo.sidecar) == "5")
            #expect(workspace.ratings[photo.id] == expectedAfterFailure)

            // Redo repair restores 5 on both files and display.
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(try field("Rating", in: context.jpeg) == "5")
            #expect(try field("Rating", in: photo.sidecar) == "5")
            #expect(workspace.ratings[photo.id] == 5)
        }
    }

    @Test func rapidFourThenFivePreservesDisplayedAndDraftRatingThroughDelayedFirstCompletion() async throws {
        let gate = EmbeddingGate(pauses: 2)
        try await withPhotos(.rawPlusJPEG, gate: gate, pauseSidecar: true) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            context.tab.selection = [photo.id]

            // Queue 4 stars (pauses at sidecar gate 1), then immediately queue 5 stars while 4 is waiting,
            // and type an unsaved caption edit while both ratings are in flight.
            try context.command(.rate4)
            try await gate.wait(for: 1)
            try context.command(.rate5)
            workspace.updateMetadata(try context.current()) { $0.caption = "Draft in progress" }
            #expect(workspace.ratings[photo.id] == 5)
            #expect(workspace.marksStore.entry(for: photo.id).displayedRating == 5)

            // Release 4 so its sidecar + JPEG finish while 5 pauses at sidecar gate 2.
            gate.resume()
            try await gate.wait(for: 2)

            // Inspect transient state WHILE 5 is still paused after 4 has completed:
            // 4 must never flash back onto displayed rating or draft, and newer typing stays intact with no spurious dirty fields.
            #expect(workspace.ratings[photo.id] == 5)
            #expect(workspace.marksStore.entry(for: photo.id).displayedRating == 5)
            #expect(workspace.marksStore.entry(for: photo.id).rating == 4)
            #expect(workspace.drafts[photo.id]?.value.rating == 5)
            #expect(workspace.drafts[photo.id]?.value.caption == "Draft in progress")
            #expect(Array(workspace.drafts[photo.id]?.edits.keys ?? [:].keys) == [.metadata(.caption)])
            #expect(context.tab.focus == photo.id)
            #expect(context.tab.selection == [photo.id])
            #expect(try field("Rating", in: photo.sidecar) == "4")

            // Release 5 and verify final files and clean draft separation.
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.ratings[photo.id] == 5)
            #expect(workspace.marksStore.entry(for: photo.id).rating == 5)
            #expect(workspace.drafts[photo.id]?.value.rating == 5)
            #expect(workspace.drafts[photo.id]?.value.caption == "Draft in progress")
            #expect(Array(workspace.drafts[photo.id]?.edits.keys ?? [:].keys) == [.metadata(.caption)])
            #expect(try field("Rating", in: photo.sidecar) == "5")
            #expect(try field("Rating", in: context.jpeg) == "5")
            #expect(context.tab.focus == photo.id)
            #expect(context.tab.selection == [photo.id])
        }
    }

    @Test func queuedColorChangeKeepsDraftCleanWithoutSpuriousLabelEdit() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            try context.command(.colorRed)
            try await gate.wait(for: 1)
            try context.command(.colorBlue)
            #expect(workspace.marksStore.entry(for: photo.id).displayedLabel == "Blue")
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            let draft = try #require(workspace.drafts[photo.id])
            #expect(draft.baseline.label == "Blue")
            #expect(draft.value.label == "Blue")
            #expect(!draft.isDirty)
            #expect(try field("Label", in: photo.sidecar) == "Blue")
        }
    }

    @Test func failedSecondRatingRevertsOptimisticDraftRatingWithoutLosingEdits() async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: [2])
        try await withPhotos(.sidecarOnly, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            try context.command(.rate4)
            try await gate.wait(for: 1)
            try context.command(.rate5)
            workspace.updateMetadata(try context.current()) { $0.caption = "Keep this draft" }
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            let draft = try #require(workspace.drafts[photo.id])
            #expect(try field("Rating", in: photo.sidecar) == "4")
            #expect(workspace.ratings[photo.id] == 4)
            #expect(workspace.marksStore.entry(for: photo.id).rating == 4)
            #expect(draft.baseline.rating == 4)
            #expect(draft.value.rating == 4)
            #expect(draft.value.caption == "Keep this draft")
            #expect(Array(draft.edits.keys) == [.metadata(.caption)])
        }
    }

    @Test func secondCaptionSaveAfterRawPlusJPEGProjectionSucceeds() async throws {
        try await withPhotos(.rawPlusJPEG) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            try context.edit { $0.caption = "First caption" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let current = try context.current()
            let draft = try #require(workspace.drafts[photo.id])
            #expect(draft.matches(current))
            #expect(workspace.inspectorDraft(for: current) != nil)
            try context.edit { $0.caption = "Second caption" }
            let action = workspace.metadataSaveAction(in: .grid, displayed: current)
            #expect(action.isEnabled)
            action.perform()
            await workspace.metadataSaves.drainWrites()
            for file in context.outputs {
                #expect(try field("description", in: file) == "Second caption")
            }
        }
    }

    @Test(arguments: [false, true])
    func partialInspectorSavePreservesNewerTypingDuringDelayedRereadAndDoesNotStampOnThrownRead(failReadback: Bool) async throws {
        // Gate the actual reread inside reconcilePartialInspectorWrite (loadFocusedMetadata uses
        // focusedMetadataReader, so call 1 on sidecarStore is the reread after JPEG fails).
        let embedGate = EmbeddingGate(failingCalls: [1])
        let readCalls = OSAllocatedUnfairLock(initialState: 0)
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        let sidecarStore = XMPStore(beforePublish: {}, afterExchange: {}, beforeRead: {
            let call = readCalls.withLock { count in
                count += 1
                return count
            }
            if call == 1 {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + .seconds(10))
                if failReadback { throw CocoaError(.fileReadCorruptFile) }
            }
        })
        let clock = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        try await withMetadataFrames(count: 2, paired: true,
                                     writer: XMPStore(beforePublish: embedGate.pause),
                                     sidecars: sidecarStore, clock: clock) { workspace, tab, photos, _ in
            defer { readRelease.signal() }
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            workspace.preferences.metadataReadOrder = .jpegSidecarRAW
            let photo = photos[0]
            let jpeg = try #require(photo.raster?.url)
            // Write initial caption "Old on JPEG" to JPEG directly before loading draft.
            let direct = XMPStore()
            let existing = try await direct.readJPEG(photo.raster!)
            _ = try await direct.embedJPEG(XMPPatch(caption: .set("Old on JPEG")), in: photo.raster!, expected: existing.version)
            let scanned = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(scanned, complete: true, marks: [:], ratings: [:])
            let current = try #require(tab.byID[photo.id])
            tab.choose(current.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.drafts[photo.id]?.value.caption == "Old on JPEG")

            workspace.updateInspectorMetadata(current, in: tab, surfaceMode: .grid) { $0.caption = "Submitted caption" }
            workspace.saveMetadata(current, in: tab, surfaceMode: .grid)

            // Wait until reconcilePartialInspectorWrite has actually entered readReviewMetadata (call 1 on sidecarStore).
            try await waitUntil { readCalls.withLock { $0 } >= 1 }
            // Type newer text DURING the reread suspension; moving draft sampling above the await would lose this!
            workspace.updateMetadata(try #require(tab.byID[photo.id])) { $0.caption = "Edited during reread" }
            readRelease.signal()
            await workspace.metadataSaves.drainWrites()

            let draft = try #require(workspace.drafts[photo.id])
            #expect(draft.value.caption == "Edited during reread")
            #expect(draft.isDirty)
            #expect(try field("description", in: photo.sidecar) == "Submitted caption")
            #expect(try field("description", in: jpeg) == "Old on JPEG")
            #expect(workspace.marksStore.hasFailedWrite(for: photo.id))
            let presentation = workspace.reviewWarning(in: .contactSheet)
            if failReadback {
                #expect(workspace.draftStore.session(for: photo.id).revision == nil)
                #expect(workspace.ratingVersions[photo.id] == nil)
                #expect(draft.baseline.caption == "Old on JPEG")
                #expect(presentation?.conflict?.isKnown == false)
                #expect(presentation?.conflict?.readError != nil)
            } else {
                #expect(draft.baseline.caption == "Old on JPEG")
                #expect(presentation?.conflict?.isKnown == true)
                #expect(presentation?.conflict?.currentValues?.caption == "Old on JPEG")
            }
        }
    }

    @Test func conflictSnapshotExposesKnownOnDiskValuesWithoutStealingDraft() async throws {
        try await withPhotos(.sidecarOnly) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            try context.edit { $0.caption = "Initial" }
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(photo.sidecar)

            // User starts editing local draft, while an outside app changes the sidecar on disk.
            try context.edit { $0.caption = "Local draft" }
            _ = try await XMPStore().apply(XMPPatch(caption: .set("Outside caption")),
                                           to: photo.sidecar, expected: saved.version, sourceFiles: [photo.primary])
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()

            let presentation = workspace.reviewWarning(in: .contactSheet)
            let conflict = try #require(presentation?.conflict)
            #expect(conflict.isKnown)
            #expect(conflict.currentValues?.caption == "Outside caption")
            #expect(conflict.differences.contains {
                $0.field == .common(.caption) && $0.inFile == "Outside caption" && $0.proposed == "Local draft"
            })
            #expect(workspace.drafts[photo.id]?.value.caption == "Local draft")
            #expect(workspace.drafts[photo.id]?.isDirty == true)
            #expect(workspace.focusedCapture?.id == photo.id)

            // A non-throwing damaged sidecar (e.g., malformed caption container) must report unknown, never a verified blank.
            let damaged = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:description><rdf:Bag><rdf:li>Malformed caption</rdf:li></rdf:Bag></dc:description>
              </rdf:Description>
            </rdf:RDF>
            """.utf8)
            try damaged.write(to: photo.sidecar, options: .atomic)
            try context.command(.saveMetadata)
            await workspace.metadataSaves.drainWrites()
            let damagedPresentation = workspace.reviewWarning(in: .contactSheet)
            let damagedConflict = try #require(damagedPresentation?.conflict)
            #expect(!damagedConflict.isKnown)
            #expect(damagedConflict.readError != nil)
            #expect(workspace.drafts[photo.id]?.value.caption == "Local draft")
        }
    }

    @Test func partialSaveRespectsExplicitClearUnreadableAndSidecarRequiredResolver() async throws {
        // Explicit clear on JPEG blocks XMP fallback under jpegSidecarRAW.
        let gate = EmbeddingGate(failingCalls: [2])
        try await withPhotos(.rawPlusJPEG, gate: gate) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            workspace.preferences.metadataReadOrder = .jpegSidecarRAW
            try context.command(.colorNone)
            await workspace.metadataSaves.drainWrites()
            try #require(try field("Label", in: context.jpeg) == "")
            try context.command(.colorRed)
            await workspace.metadataSaves.drainWrites()
            let current = try context.current()
            let normal = try await XMPStore().readReviewMarks(for: [current], readOrder: .jpegSidecarRAW).first ?? nil
            #expect((normal?.label ?? "") == "")
            #expect(workspace.marksStore.entry(for: photo.id).displayedLabel == "")
            #expect(try field("Label", in: photo.sidecar) == "Red")
        }

        // Unreadable tag on disk fails cleanly for both chained toggles without fabricating an intent.
        try await withPhotos(.sidecarOnly) { context in
            let workspace = context.workspace
            let photo = context.photo
            workspace.preferences.autoAdvance = false
            let damaged = Data("""
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:photomechanic="http://ns.camerabits.com/photomechanic/1.0/"
                photomechanic:Tagged="not-a-bool"/>
            </rdf:RDF>
            """.utf8)
            try damaged.write(to: photo.sidecar, options: .atomic)
            let scanned = try await scanTestCaptures(in: context.tab.lease.url)
            context.tab.replaceCaptures(scanned, complete: true, marks: [:], ratings: [:])
            let refreshed = try context.current()
            context.tab.choose(refreshed.id, extending: false, toggling: false)
            _ = workspace.registerReviewMark(nil, for: [refreshed], in: context.tab, mode: .grid)
            _ = workspace.registerReviewMark(nil, for: [refreshed], in: context.tab, mode: .grid)
            await workspace.metadataSaves.drainWrites()
            #expect(try Data(contentsOf: photo.sidecar) == damaged)
            #expect(workspace.marksStore.error(for: photo.id) != nil)
        }
    }

    @Test func recheckingReleasedPhotosPreservesNewerSaveAcceptedDuringOnFinished() async throws {
        try await withPhotos(.sidecarOnly) { context in
            let workspace = context.workspace
            let photo = context.photo
            let (firstHookEnteredStream, firstHookEntered) = AsyncStream<Void>.makeStream()
            let (firstHookReleaseStream, firstHookRelease) = AsyncStream<Void>.makeStream()
            let (secondExecReleaseStream, secondExecRelease) = AsyncStream<Void>.makeStream()

            let firstID = UUID()
            let firstEdit = PendingMetadataEdit(.save(firstID, .sidecar), captures: [photo])
            let firstHooks = MetadataWriteHooks(
                onFinished: { _, _, _ in
                    firstHookEntered.yield()
                    firstHookEntered.finish()
                    var it = firstHookReleaseStream.makeAsyncIterator()
                    _ = await it.next()
                }
            )
            let firstTask = workspace.metadataSaves.register(
                firstEdit, marks: workspace.marksStore, hooks: firstHooks,
                submit: { hooks in
                    workspace.metadataSaves.worker.enqueue(
                        id: firstID, captures: [photo],
                        writesImage: { _, _ in false },
                        execute: { (_, _: Void?, _, _) in MetadataBatch.Result(jobID: firstID, outcomes: []) },
                        failedPreparation: { e, p in .rejected(e, jobID: firstID, captures: p, policy: .sidecar) },
                        stoppedWhileQueued: { p in .rejected(CancellationError(), jobID: firstID, captures: p, policy: .sidecar) },
                        hooks: hooks
                    )
                },
                complete: { _ in },
                finished: { _ in }
            )

            // Wait until first job is paused inside its onFinished hook (after Core already computed `released`).
            var enteredIterator = firstHookEnteredStream.makeAsyncIterator()
            _ = await enteredIterator.next()

            // Accept a second save on the SAME photo while first's onFinished is suspended, keeping second's execute paused.
            let secondID = UUID()
            let secondEdit = PendingMetadataEdit(.save(secondID, .sidecar), captures: [photo])
            let secondTask = workspace.metadataSaves.register(
                secondEdit, marks: workspace.marksStore,
                submit: { hooks in
                    workspace.metadataSaves.worker.enqueue(
                        id: secondID, captures: [photo],
                        writesImage: { _, _ in false },
                        execute: { (_, _: Void?, _, _) in
                            var it = secondExecReleaseStream.makeAsyncIterator()
                            _ = await it.next()
                            return MetadataBatch.Result(jobID: secondID, outcomes: [])
                        },
                        failedPreparation: { e, p in .rejected(e, jobID: secondID, captures: p, policy: .sidecar) },
                        stoppedWhileQueued: { p in .rejected(CancellationError(), jobID: secondID, captures: p, policy: .sidecar) },
                        hooks: hooks
                    )
                },
                complete: { _ in },
                finished: { _ in }
            )

            // Let first finish completely while second is still paused.
            firstHookRelease.yield()
            firstHookRelease.finish()
            await firstTask.value

            // Both isWriting and hasAdmission MUST remain true because second is still active!
            #expect(workspace.marksStore.isWriting(photo.id))
            #expect(workspace.metadataSaves.hasAdmission(for: photo.id))
            #expect(workspace.metadataSaves.write(for: photo.id) != nil)

            // Release second and verify full cleanup.
            secondExecRelease.yield()
            secondExecRelease.finish()
            await secondTask.value
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.marksStore.isWriting(photo.id))
            #expect(!workspace.metadataSaves.hasAdmission(for: photo.id))
            #expect(workspace.metadataSaves.write(for: photo.id) == nil)
        }
    }

    @Test func autosaveBoundariesAreIdempotentAcrossViewRecreationFieldDepartureSaveAndNextCloseAndQuit() async throws {
        let clock = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore(), clock: clock) { workspace, tab, photos, _ in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.autoAdvance = false
            let photo = photos[0]
            let other = photos[1]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            // 1. Edit caption and fire multiple overlapping autosave flush boundaries (view recreation + onDisappear + onSubmit + field departure).
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Idempotent caption" }
            #expect(workspace.hasScheduledMetadataAutosave(for: photo))
            workspace.finishMetadataAutosave(for: photo.id, in: tab.id)
            workspace.finishMetadataAutosave(for: photo.id, in: tab.id)
            workspace.finishMetadataAutosave(for: photo.id)
            workspace.finishMetadataAutosaves(in: tab)
            await workspace.metadataSaves.drainWrites()

            #expect(try field("description", in: photo.sidecar) == "Idempotent caption")
            // Only ONE Undo step must exist for that edit (no duplicate submits or split Undo steps).
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
            let undo = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
            try #require(undo.isEnabled)
            undo.perform()
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))

            // 2. Edit again and trigger Save & Next (flushes photo and advances cleanly to other).
            let refreshedPhoto = try #require(tab.byID[photo.id])
            workspace.updateInspectorMetadata(refreshedPhoto, in: tab, surfaceMode: .grid) { $0.caption = "Saved before next" }
            let action = workspace.metadataSaveAction(in: .grid, displayed: refreshedPhoto) {
                workspace.saveMetadata(refreshedPhoto, advance: true, surfaceMode: .grid)
            }
            try #require(action.isEnabled)
            action.perform()
            await workspace.focusedMetadataTask?.value
            #expect(workspace.focusedCapture?.id == other.id)
            // Edit second photo, then close tab (finishes autosave cleanly) and Quit (drains cleanly).
            let currentOther = try #require(tab.byID[other.id])
            workspace.updateInspectorMetadata(currentOther, in: tab, surfaceMode: .grid) { $0.caption = "Saved on close" }
            workspace.close(tab)
            let quitReady = await workspace.prepareToQuit().value
            #expect(quitReady)
            #expect(try field("description", in: photo.sidecar) == "Saved before next")
            #expect(try field("description", in: other.sidecar) == "Saved on close")
        }
    }

    @Test func paneRecreationWithSameActiveTargetAndDetailsVisibleKeepsTypingPendingWhileGenuineDepartureFlushesOnce() async throws {
        let clock = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        try await withMetadataFrames(count: 2, paired: false, writer: XMPStore(), clock: clock) { workspace, tab, photos, _ in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.autoAdvance = false
            let photo = photos[0]
            let other = photos[1]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            // 1. Start typing, then simulate SwiftUI pane layout/recreation (.onDisappear while Details stays visible
            // and the same photo remains the active editing target). Must keep typing pending with zero writes and
            // keep the same unsettled Undo reservation (no premature save or history boundary).
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Part one" }
            #expect(workspace.hasScheduledMetadataAutosave(for: photo))
            let reservedUndo = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(!reservedUndo.settled)
            workspace.finishMetadataAutosaveIfDeparting(for: photo.id, in: tab.id, surfaceMode: .grid, detailsVisible: true)
            workspace.finishMetadataAutosaveIfDeparting(for: photo.id, in: tab.id, surfaceMode: .grid, detailsVisible: true)
            #expect(workspace.hasScheduledMetadataAutosave(for: photo))
            #expect(!workspace.metadataSaves.hasWork)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == reservedUndo.id)
            #expect(!reservedUndo.settled)

            // 2. Make a second edit before genuine departure and recreate the pane again: still pending in the same edit session.
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Part one + Part two" }
            workspace.finishMetadataAutosaveIfDeparting(for: photo.id, in: tab.id, surfaceMode: .grid, detailsVisible: true)
            #expect(workspace.hasScheduledMetadataAutosave(for: photo))
            #expect(!workspace.metadataSaves.hasWork)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == reservedUndo.id)
            #expect(!reservedUndo.settled)

            // 3. Genuine hide Details (overlapping prepareFocusForHiding + onChange(isPaneVisible: false) + onDisappear)
            // flushes ONCE with the combined edit and settles that single Undo step.
            workspace.prepareFocusForHiding([.details], in: .contactSheet)
            workspace.finishMetadataAutosaveIfDeparting(for: photo.id, in: tab.id, surfaceMode: .grid, detailsVisible: false)
            workspace.finishMetadataAutosaveIfDeparting(for: photo.id, in: tab.id, surfaceMode: .grid, detailsVisible: false)
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.hasScheduledMetadataAutosave(for: photo))
            #expect(reservedUndo.settled)
            #expect(try field("description", in: photo.sidecar) == "Part one + Part two")
            let undo = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
            try #require(undo.isEnabled)
            undo.perform()
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))

            // 4. Genuine navigation (Details still visible, active editing target changed) flushes ONCE.
            let refreshedPhoto = try #require(tab.byID[photo.id])
            workspace.updateInspectorMetadata(refreshedPhoto, in: tab, surfaceMode: .grid) { $0.caption = "Flushed on navigate" }
            #expect(workspace.hasScheduledMetadataAutosave(for: refreshedPhoto))
            tab.choose(other.id, extending: false, toggling: false)
            workspace.finishMetadataAutosaveIfDeparting(for: refreshedPhoto.id, in: tab.id, surfaceMode: .grid, detailsVisible: true)
            workspace.finishMetadataAutosaveIfDeparting(for: refreshedPhoto.id, in: tab.id, surfaceMode: .grid, detailsVisible: true)
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.hasScheduledMetadataAutosave(for: refreshedPhoto))
            #expect(try field("description", in: photo.sidecar) == "Flushed on navigate")

            // 5. Genuine field departure, tab close, and Quit each flush once cleanly.
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            let currentOther = try #require(tab.byID[other.id])
            workspace.updateInspectorMetadata(currentOther, in: tab, surfaceMode: .grid) { $0.caption = "Field depart" }
            workspace.finishMetadataAutosave(for: currentOther.id, in: tab.id)
            await workspace.metadataSaves.drainWrites()
            #expect(try field("description", in: other.sidecar) == "Field depart")

            let updatedOther = try #require(tab.byID[other.id])
            workspace.updateInspectorMetadata(updatedOther, in: tab, surfaceMode: .grid) { $0.caption = "Flushed on close" }
            workspace.close(tab)
            let quitReady = await workspace.prepareToQuit().value
            #expect(quitReady)
            #expect(try field("description", in: other.sidecar) == "Flushed on close")
        }
    }

    // The generated files have one small UTF-8 XMP packet. Reading its RDF with
    // XMLDocument avoids the app's merged metadata reader and its draft cache.
    private func field(_ name: String, in url: URL) throws -> String? {
        let bytes = try Data(contentsOf: url)
        guard let first = bytes.range(of: Data("<rdf:RDF".utf8)) else { return nil }
        let last = try #require(bytes.range(of: Data("</rdf:RDF>".utf8), in: first.lowerBound..<bytes.endIndex))
        let xml = try XMLDocument(data: bytes[first.lowerBound..<last.upperBound], options: .nodeLoadExternalEntitiesNever)
        let path = name == "description"
            ? "//*[local-name()='description']//*[local-name()='li']"
            : "//*[local-name()='\(name)'] | //@*[local-name()='\(name)']"
        return try xml.nodes(forXPath: path).first?.stringValue
    }

    private struct Context {
        let workspace: Workspace
        let tab: ReviewTab
        let support: URL
        let photo: PhotoCapture
        let other: PhotoCapture
        let jpeg: URL
        let outputs: [URL]

        @MainActor func current() throws -> PhotoCapture { try #require(tab.byID[photo.id]) }

        @MainActor func edit(_ change: (inout XMPMetadata) -> Void) throws {
            workspace.updateInspectorMetadata(try current(), in: tab, surfaceMode: .grid, edit: change)
        }

        @MainActor func command(_ command: ShortcutCommand) throws {
            let action = workspace.reviewCommandAction(command, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
        }

        @MainActor func saveAndNext() throws {
            let photo = try current()
            let action = workspace.metadataSaveAction(in: .grid, displayed: photo) {
                workspace.saveMetadata(photo, advance: true, surfaceMode: .grid)
            }
            try #require(action.isEnabled)
            action.perform()
            try #require(workspace.focusedCapture?.id == other.id)
        }

        @MainActor func quit() async -> Bool {
            await workspace.prepareToQuit().value
        }
    }

    private func withPhotos(
        _ destination: Destination, gate: EmbeddingGate = EmbeddingGate(), pauseSidecar: Bool = false,
        test: (Context) async throws -> Void
    ) async throws {
        let gateSidecar = destination == .sidecarOnly || (destination == .rawPlusJPEG && pauseSidecar)
        let gated = XMPStore(beforePublish: gate.pause)
        // Navigation and Save flush these edits. Never race a wall-clock debounce.
        let clock = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        try await withMetadataFrames(count: 2, paired: destination == .rawPlusJPEG,
                                     writer: gateSidecar ? XMPStore() : gated,
                                     sidecars: gateSidecar ? gated : XMPStore(), clock: clock) { workspace, tab, photos, support in
            defer { gate.resumeAll() }
            workspace.preferences.metadataWriteMode = destination == .sidecarOnly ? .sidecar : .sidecarAndJPEG
            let photo = photos[0]
            let jpeg = try #require(photo.raster?.url)
            let outputs = switch destination {
            case .standaloneJPEG: [jpeg]
            case .sidecarOnly: [photo.sidecar]
            case .rawPlusJPEG: [photo.sidecar, jpeg]
            }
            let neighbors = try photos[1].files.map { try Data(contentsOf: $0.url) }
            let original = try Data(contentsOf: jpeg)
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await test(Context(workspace: workspace, tab: tab, support: support, photo: photo,
                                   other: photos[1], jpeg: jpeg, outputs: outputs))
            #expect(try photos[1].files.map { try Data(contentsOf: $0.url) } == neighbors)
            #expect(!FileManager.default.fileExists(atPath: photos[1].sidecar.path))
            if destination == .sidecarOnly { #expect(try Data(contentsOf: jpeg) == original) }
            if destination == .standaloneJPEG { #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path)) }
        }
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

}
