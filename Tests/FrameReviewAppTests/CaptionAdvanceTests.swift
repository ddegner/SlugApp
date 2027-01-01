import AppKit
import CoreGraphics
import Dispatch
import Foundation
@testable import FrameReviewCore
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct CaptionAdvanceTests {
    @Test(arguments: [false, true])
    func closingAFolderDefersDiscardUntilTheUserDecides(discard: Bool) async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            defer { workspace.discardEditorialPaste(for: target) }
            let original = try Data(contentsOf: target.primary.url)
            let selection = tab.selection
            workspace.close(tab)
            let request = try #require(workspace.selectionMetadataState.departure)
            #expect(request.applyTitle == "Apply to 1 Photo" && request.window == .contactSheet)
            #expect(workspace.tabs.contains { $0 === tab } && workspace.hasReviewModal)
            workspace.close(tab)
            #expect(workspace.selectionMetadataState.departure?.id == request.id)

            workspace.resolveSelectionMetadataDeparture(request, decision: discard ? .discard : .cancel)
            #expect(workspace.selectionMetadataState.departure == nil && !workspace.hasReviewModal)
            #expect(workspace.tabs.contains { $0 === tab } == !discard)
            #expect((workspace.editorialPastes[target.id] != nil) == !discard)
            #expect(tab.selection == selection)
            #expect(try Data(contentsOf: target.primary.url) == original)
            #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecar, .sidecarAndJPEG, .jpeg])
    func marksKeepASinglePasteAndApplyFollowsTheLastMark(_ policy: MetadataWritePolicy) async throws {
        try await withShortlist(mode: .grid, writeMode: policy) { workspace, tab, captures in
            let target = captures[0]
            tab.scope = .all
            tab.selection = []
            workspace.changeFilters()
            await workspace.focusedMetadataTask?.value
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[target.id])
            paste.draft.edit(.metadata(.caption), value: .text("After marking"))
            let rating = try #require(workspace.registerReviewMark(.rating(4), for: [target], in: tab, mode: .grid))
            await rating.value
            #expect(workspace.selectionMetadataState.departure == nil && workspace.editorialPastes[target.id] === paste)
            let current = try #require(tab.focused)
            #expect(try await workspace.metadata.readReviewMetadata(for: current).values.caption != "After marking")
            try #require(workspace.registerReviewMark(.tag(true), for: [current], in: tab, mode: .grid) != nil)
            try #require(workspace.registerReviewMark(.label(.blue), for: [current], in: tab, mode: .grid) != nil)
            let apply = workspace.metadataSaveAction(in: .grid)
            try #require(apply.isEnabled)
            apply.perform()
            #expect(!workspace.metadataSaveAction(in: .grid).isEnabled)
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.selectionMetadataState.departure == nil && workspace.editorialPastes[target.id] == nil)
            #expect(tab.selection.isEmpty && tab.focus == target.id)
            let saved = try await XMPStore().readReviewMetadata(for: #require(tab.focused))
            #expect(saved.values.caption == "After marking" && saved.values.rating == 4)
            #expect(saved.tagged == true && saved.values.label == LocalLabel.blue.title)
        }
    }

    @Test func pasteCanBeCheckedAndAppliedWhileARatingPublishes() async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .grid, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, captures in
            defer { gate.resume() }
            let photo = captures[0]
            tab.selection = []
            tab.scope = .all
            workspace.changeFilters()
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.inspectorDraft(for: photo) != nil)
            workspace.editorialClipboard = EditorialClipboard(sourceName: "Copy.JPG",
                snapshot: .init(values: XMPMetadata(caption: "Copied"), creators: []))
            workspace.preferences.metadataPasteFields = [.metadata(.caption)]
            gate.arm()
            let rating = try #require(workspace.registerReviewMark(.rating(4), for: [photo], in: tab, mode: .grid))
            try await waitUntil { gate.entered }
            let paste = workspace.pasteMetadataAction(in: .grid)
            try #require(paste.isEnabled)
            paste.perform()
            let apply = workspace.metadataSaveAction(in: .grid)
            try #require(apply.isEnabled)
            apply.perform()
            let submitted = try #require(workspace.metadataSaves.write(for: photo.id))
            #expect(workspace.editorialPastes[photo.id] == nil)
            gate.resume()
            await rating.value
            await submitted.value
            let result = try await workspace.metadata.read(photo.sidecar)
            #expect(result.metadata.caption == "Copied")
            #expect(result.metadata.rating == 4)
            #expect(workspace.editorialPastes[photo.id] == nil)
        }
    }

    @Test(arguments: [true, false])
    func previewMarkAsksBeforeAdvancingAwayFromAPaste(autoAdvance: Bool) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, captures in
            let target = captures[0]
            tab.selection = []
            workspace.preferences.autoAdvance = autoAdvance
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let task = workspace.registerReviewMark(.tag(false), for: [target], in: tab, mode: .preview)
            if autoAdvance {
                let request = try #require(workspace.selectionMetadataState.departure)
                #expect(task == nil && tab.focus == target.id)
                workspace.resolveSelectionMetadataDeparture(request, decision: .discard)
                #expect(tab.focus == captures[1].id && workspace.editorialPastes[target.id] == nil)
            } else {
                #expect(task != nil && workspace.selectionMetadataState.departure == nil)
                await task?.value
                #expect(tab.focus == target.id && workspace.editorialPastes[target.id] != nil)
                workspace.discardEditorialPaste(for: try #require(tab.focused))
            }
            await workspace.metadataSaves.drainWrites()
        }
    }

    @Test func markCannotApproveAnOutsideEditDuringAPaste() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let target = captures[0]
            tab.selection = []
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[target.id])
            paste.draft.edit(.metadata(.caption), value: .text("Proposed"))
            let writer = XMPStore()
            let original = paste.expectedSidecarVersion
            _ = try await writer.apply(XMPPatch(caption: .set("External")), to: target.sidecar, expected: original)
            let task = try #require(workspace.registerReviewMark(.rating(3), for: [target], in: tab, mode: .grid))
            await task.value
            await workspace.focusedMetadataTask?.value
            #expect(paste.expectedSidecarVersion == original)
            workspace.metadataSaveAction(in: .grid).perform()
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.editorialPastes[target.id] === paste)
            let metadata = try await writer.read(target.sidecar).metadata
            #expect(metadata.caption == "External" && metadata.rating == 3)
        }
    }

    @Test(arguments: [true, false])
    func filtersAskOnlyWhenThePasteTargetOrSelectionChanges(selected: Bool) async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            tab.selection = selected ? [target.id] : []
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[target.id])
            workspace.setFilenameQuery(target.filename, in: tab)
            #expect(tab.filenameQuery == target.filename && tab.focus == target.id)
            workspace.clearReviewFilters(in: tab)
            #expect(workspace.selectionMetadataState.departure == nil && workspace.editorialPastes[target.id] === paste)
            #expect(tab.filenameQuery.isEmpty && tab.focus == target.id)
            if selected {
                workspace.select(captures[1].id, modifiers: .command)
            } else {
                workspace.applyReviewFilter(.scope(.selected))
            }
            let request = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.focus == target.id && tab.scope == .all)
            workspace.resolveSelectionMetadataDeparture(request, decision: .discard)
            #expect(workspace.editorialPastes[target.id] == nil)
        }
    }

    @Test func filteringAnUnselectedPhotoWaitsForItsPaste() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            tab.selection = []
            tab.focus = target.id
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let query = captures[2].filename
            workspace.setFilenameQuery(query, in: tab)
            let request = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.filenameQuery.isEmpty && tab.focus == target.id)
            workspace.resolveSelectionMetadataDeparture(request, decision: .discard)
            #expect(workspace.editorialPastes[target.id] == nil)
            #expect(tab.filenameQuery == query && tab.focus != target.id)
            #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
        }
    }

    @Test func untouchedPasteDoesNotBlockDeliveryOrClosing() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            let fields = workspace.preferences.metadataPasteFields
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[target.id]?.draft)
            paste.setAll(false)
            #expect(workspace.deliveryHandoffBlock(for: target) == nil)
            workspace.close(tab)
            #expect(workspace.selectionMetadataState.departure == nil && workspace.editorialPastes[target.id] == nil)
            #expect(workspace.preferences.metadataPasteFields == fields)
        }
    }

    @Test func obsoleteDiscardConfirmationCannotCloseAFolderOrReplaceTheCurrentRequest() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            defer { workspace.discardEditorialPaste(for: target) }
            workspace.close(tab)
            let old = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(old, decision: .cancel)
            workspace.close(tab)
            let current = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(old, decision: .discard)
            #expect(workspace.selectionMetadataState.departure?.id == current.id)
            #expect(workspace.tabs.contains { $0 === tab })
            workspace.resolveSelectionMetadataDeparture(current, decision: .cancel)
        }
    }

    @Test func cancelingQuitPreservesPastedMetadataAndTheRunningTransfer() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let target = captures[0]
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let transfer = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
            workspace.transferWorkflow.task = transfer
            defer {
                transfer.cancel()
                workspace.transferWorkflow.task = nil
                workspace.discardEditorialPaste(for: target)
            }
            var quitRequested = false
            #expect(workspace.deferSelectionMetadataDeparture { quitRequested = true })
            let request = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(request, decision: .cancel)
            #expect(!quitRequested && !workspace.isQuitting)
            let quit = await workspace.prepareToQuit { _ in
                Issue.record("The active edit must be resolved before stopping the transfer.")
                return false
            }.value
            #expect(!quit && !workspace.isQuitting)
            #expect(!transfer.isCancelled && workspace.editorialPastes[target.id] != nil)
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
        }
    }

    @Test func closingAFolderReleasesTheEditorAndKeepsTheAcceptedPaste() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let target = captures[0]
            tab.selection = [target.id]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await stagePaste(from: captures[2], onto: target, in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[target.id])
            paste.draft.edit(.metadata(.caption), value: .text("Closing"))
            workspace.saveMetadata(target)
            workspace.close(tab)
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(workspace.tabs.isEmpty && workspace.editorialPastes[target.id] == nil)
            await workspace.metadataSaves.drainWrites()
            #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == "Closing")
        }
    }

    @Test(arguments: ["trash", "mark", "inspect", "browse", "select", "deselect"])
    func departureCannotRedirectACommandToAReusedPhotoID(_ route: String) async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let original = captures[0]
            tab.selection = [original.id]
            try await stagePaste(from: captures[2], onto: original, in: tab, workspace: workspace)
            let target = ["browse", "select"].contains(route) ? captures[1] : original
            switch route {
            case "trash":
                workspace.requestPhotoTrash([original], in: tab, window: .contactSheet) { _, _, _ in
                    Issue.record("A replacement reached Trash")
                    throw CancellationError()
                }
            case "mark": workspace.registerReviewMark(.tag(false), for: [original], in: tab, mode: .grid)
            case "inspect": workspace.presentOnePhoto(original, in: tab)
            case "deselect":
                tab.focus = captures[1].id
                workspace.clearSelection(surfaceMode: .grid, keepingFocus: true)
            case "browse":
                // A pending paste follows focus only when the selection is empty.
                tab.selection = []
                workspace.browsePhoto(target.id, in: tab, mode: .grid)
            default: workspace.select(target.id)
            }
            let request = try #require(workspace.selectionMetadataState.departure)
            let bytes = try testJPEG(red: 0.8)
            try bytes.write(to: target.primary.url, options: .atomic)
            for try await scan in PhotoLibrary.scan(tab.lease.url) where scan.isComplete {
                tab.replaceCaptures(scan.captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            }
            let replacement = try #require(tab.byID[target.id])
            try #require(replacement.primary != target.primary)
            let focus = tab.focus
            let selection = tab.selection
            workspace.resolveSelectionMetadataDeparture(request, decision: .discard)
            #expect(workspace.dropTransferTask == nil)
            #expect(workspace.metadataSaves.acceptedEdits.isEmpty)
            #expect(workspace.notice == XMPStoreError.sourceChanged.localizedDescription)
            #expect(tab.mode == .grid && tab.focus == focus && tab.selection == selection)
            #expect(try Data(contentsOf: target.primary.url) == bytes)
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecar, .jpeg])
    func selectAllFollowsVerifiedPasteWithoutAddingArrivals(_ policy: MetadataWritePolicy) async throws {
        try await withShortlist(mode: .grid, writeMode: policy) { workspace, tab, captures in
            tab.scope = .all
            tab.selection = [captures[0].id]
            workspace.changeFilters()
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try await stagePaste(from: captures[2], onto: captures[0], in: tab, workspace: workspace)
            let paste = try #require(workspace.editorialPastes[captures[0].id])
            paste.draft.edit(.metadata(.caption), value: .text("Verified"))
            workspace.selectAll(surfaceMode: .grid)
            let request = try #require(workspace.selectionMetadataState.departure)
            try testJPEG().write(to: tab.lease.url.appending(path: "New.JPG"))
            for try await scan in PhotoLibrary.scan(tab.lease.url) where scan.isComplete {
                tab.replaceCaptures(scan.captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            }
            workspace.resolveSelectionMetadataDeparture(request, decision: .save)
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(tab.selection == Set(captures.map(\.id)))
            await workspace.metadataSaves.drainWrites()
            let updated = try #require(tab.byID[captures[0].id])
            #expect(updated != captures[0])
            #expect(try await XMPStore().readReviewMetadata(for: updated).values.caption == "Verified")
        }
    }

    private func stagePaste(from source: PhotoCapture, onto target: PhotoCapture,
                            in tab: ReviewTab, workspace: Workspace) async throws {
        let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: source)
        let version = try await workspace.metadata.read(target.sidecar).version
        workspace.editorialPastes[target.id] = SingleEditorialPaste(
            tabID: tab.id, capture: target, expectedSidecarVersion: version,
            clipboard: EditorialClipboard(sourceName: source.filename, snapshot: snapshot), fields: [.metadata(.caption)]
        )
    }

    @Test func cleanCaptionNavigatesInBothDirectionsWithoutWriting() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let last = captures[2]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.inspectorDraft(for: first)?.isDirty == false)

            var destination: String?
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview) { destination = $0 }
            #expect(destination == last.id)
            await workspace.focusedMetadataTask?.value
            workspace.saveMetadata(last, advance: true, surfaceMode: .preview, direction: -1) { destination = $0 }
            #expect(destination == first.id)
            #expect(tab.focused == first)
            #expect(captures.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        }
    }

    @Test func previewPasteFollowsTheCaptionDestinationWithoutChangingSheetSelection() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, captures in
            let first = captures[0], second = captures[1]
            tab.selection = [first.id]
            try await editCaption("Copied in Preview", for: first, in: workspace)
            try await #require(workspace.copyEditorialMetadata(from: first)).value
            let destination = try await saveAndWait(first, in: workspace)
            try #require(destination == second.id)
            try #require(tab.focused?.id == second.id && tab.selection == [first.id])
            #expect(workspace.canPasteEditorialMetadata(in: .grid))
            try #require(workspace.canPasteEditorialMetadata(in: .preview))
            workspace.pasteEditorialMetadata(surface: .preview)
            #expect(workspace.editorialPastes[second.id]?.clipboard.snapshot.values.caption == "Copied in Preview")
            #expect(workspace.editorialPastes[first.id] == nil)
            workspace.discardEditorialPaste(for: second)
            await workspace.metadataSaves.drainWrites()
        }
    }

    @Test func clipboardFreezesUnsavedCaptionAndPasteWritesOnlyAfterSave() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let first = captures[0]
            let target = captures[2]
            tab.selection = [first.id]
            defer { workspace.discardEditorialPaste(for: target) }
            try await editCaption("Copied before saving", for: first, in: workspace)
            try await #require(workspace.copyEditorialMetadata()).value
            try #require(workspace.editorialClipboard?.snapshot.values.caption == "Copied before saving")
            workspace.updateMetadata(first) { $0.caption = "Later edit on the source" }
            tab.selection = [target.id]
            tab.focus = target.id
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.canPasteEditorialMetadata)
            let sourceBytes = try Data(contentsOf: target.primary.url)

            workspace.pasteEditorialMetadata()
            #expect(workspace.editorialPastes[target.id]?.clipboard.sourceName == first.filename)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == target.filename + " · Pending metadata paste")
            #expect(workspace.editorialPastes[target.id]?.clipboard.snapshot.values.caption == "Copied before saving")
            #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))

            let paste = try #require(workspace.editorialPastes[target.id]?.draft)
            #expect(paste.checked.isEmpty && !paste.canApply)
            #expect(paste.value(for: .metadata(.caption)) == .shared(.text("Copied before saving")))
            workspace.saveMetadata(target, advance: true)
            #expect(workspace.metadataPending.isEmpty && tab.focus == target.id)
            #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
            paste.setChecked(true, for: .metadata(.caption))
            #expect(paste.canApply)
            workspace.saveMetadata(target)
            try await waitUntil { workspace.metadataPending.isEmpty }
            #expect(workspace.metadataErrors[target.id] == nil)
            #expect(workspace.editorialPastes[target.id] == nil)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
            #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == "Copied before saving")
            #expect(workspace.drafts[first.id]?.value.caption == "Later edit on the source")
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
            #expect(try Data(contentsOf: target.primary.url) == sourceBytes)
        }
    }

    @Test func clipboardPasteCannotOverwriteSidecarCreatedAfterStaging() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let target = captures[2]
            tab.selection = [first.id]
            defer { workspace.discardEditorialPaste(for: target) }
            try await editCaption("Source", for: first, in: workspace)
            try await #require(workspace.copyEditorialMetadata()).value
            tab.selection = [target.id]
            tab.focus = target.id
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.canPasteEditorialMetadata)
            workspace.pasteEditorialMetadata()
            let paste = try #require(workspace.editorialPastes[target.id]?.draft)
            paste.setChecked(true, for: .metadata(.caption))
            let writer = XMPStore()
            let version = try await writer.read(target.sidecar).version
            let external = try await writer.apply(
                XMPPatch(caption: .set("External caption")), to: target.sidecar, expected: version
            )

            workspace.saveMetadata(target, advance: true, surfaceMode: .preview)
            let destination = tab.focused
            #expect(destination != target)
            try await waitUntil { workspace.metadataPending.isEmpty }
            #expect(try await writer.read(target.sidecar) == external)
            #expect(workspace.hasPendingEditorialPaste(for: target.id))
            #expect(workspace.metadataErrors[target.id] != nil)
            #expect(tab.focused == destination)
        }
    }

    @Test func largeSelectionLoadsOnceAndFocusMovementDoesNotRestartIt() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, _ in
            let image = try testJPEG()
            let folder = tab.lease.url
            try await Task.detached(priority: .utility) {
                for index in 0..<2995 {
                    try image.write(to: folder.appending(path: "Scale-\(index).jpg"))
                }
            }.value
            tab.scope = .all
            workspace.refresh()
            try await #require(tab.scanTask).value
            try #require(tab.visible.count == 3000)
            workspace.selectAll()
            try #require(workspace.selectionMetadataScope?.count == 3000)
            #expect(workspace.selectionMetadataLoadTask == nil)
            #expect(workspace.selectionMetadataSession == nil)

            workspace.refreshSelectionMetadata()
            let session = try #require(workspace.selectionMetadataSession)
            try await #require(workspace.selectionMetadataLoadTask).value
            #expect(session.value(for: .metadata(.caption)) == .empty)
            #expect(session.message == nil)

            for _ in 0..<15 { workspace.moveFocus(by: 1, surfaceMode: .grid) }
            #expect(workspace.selectionMetadataSession === session)
            #expect(workspace.selectionMetadataLoadTask == nil)
            #expect(workspace.metadataPending.isEmpty)
        }
    }

    @Test(arguments: [ReviewMode.grid, .preview])
    func savesAndAdvancesWithinTheVisibleShortlist(_ mode: ReviewMode) async throws {
        try await withShortlist(mode: mode, writeMode: .sidecar) { workspace, tab, captures in
            let first = captures[0]
            let intervening = captures[1]
            let next = captures[2]
            let hidden = captures[3]
            let selection = tab.selection
            let sourceBytes = try Data(contentsOf: first.primary.url)
            try #require(workspace.currentSelection.map(\.id) == [first.id, next.id])
            try #require(tab.visible.contains(intervening) && !tab.visible.contains(hidden))

            if mode == .grid {
                try #require(workspace.selectionMetadataScope(in: .grid)?.captureIDs == [first.id, next.id])
                #expect(!workspace.metadataSaveAction(in: .grid, displayed: first, advance: {}).isEnabled)
                workspace.presentOnePhoto(first, in: tab)
            }
            try await editCaption("First keeper", for: first, in: workspace)
            let destination = try await saveAndWait(first, in: workspace)

            #expect(destination == next.id)
            #expect(tab.focused == next)
            #expect(tab.selection == selection)
            #expect(workspace.currentSelection.map(\.id) == [first.id, next.id])
            #expect(workspace.metadataErrors[first.id] == nil)
            #expect(workspace.drafts[first.id]?.isDirty == false)
            let saved = try await workspace.metadata.read(first.sidecar)
            #expect(saved.metadata.caption == "First keeper")
            #expect(try Data(contentsOf: first.primary.url) == sourceBytes)
            for untouched in captures.dropFirst() {
                #expect(!FileManager.default.fileExists(atPath: untouched.sidecar.path))
            }
        }
    }

    @Test func saveAndAdvanceRequiresTheDisplayedDraftAndRejectsStaleFocus() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], other = photos[2]
            tab.selection = [first.id]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.inspectorDraft(for: first) != nil)
            var advances = 0
            let save = workspace.metadataSaveAction(in: .grid, displayed: first)
            #expect(!save.isEnabled && save.disabledReason != nil)
            let next = workspace.metadataSaveAction(in: .grid, displayed: first) { advances += 1 }
            try #require(next.isEnabled)
            next.perform()
            #expect(advances == 1)
            tab.selection = [other.id]
            tab.focus = other.id
            next.perform()
            #expect(advances == 1)
            #expect(!workspace.metadataSaveAction(in: .grid, displayed: first).isEnabled)
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        }
    }

    @Test func previewWaitsOnlyForRapidRepeatsOfTheSameNavigationKey() throws {
        var keys = PreviewNavigationKeys()
        let next = ShortcutChord(key: "rightArrow")
        func step(_ time: TimeInterval, repeating: Bool = true, chord: ShortcutChord? = nil) {
            keys.press(ReviewKeyEvent(chord: chord ?? next, repeating: repeating, timestamp: time))
        }

        step(1, repeating: false)
        step(1.5) // The long initial macOS repeat delay is still an ordinary step.
        #expect(keys.pause == nil)
        step(1.54)
        let pause = try #require(keys.pause)
        step(1.58, repeating: false)
        #expect(pause.isCancelled && keys.pause == nil)
        step(1.65) // Exactly 70 ms is already slow enough to leave the editor alone.
        #expect(keys.pause == nil)
        step(1.68, chord: .init(key: "leftArrow"))
        #expect(keys.pause == nil)
        step(1.71, chord: .init(key: "leftArrow"))
        let second = try #require(keys.pause)
        keys.end()
        #expect(second.isCancelled && keys.pause == nil)
        step(1.74, chord: .init(key: "leftArrow"))
        #expect(keys.pause == nil)
    }

    @Test(arguments: [ReviewKeySurface.canvas, .filmstrip])
    func rapidPreviewStepsSkipSupersededCaptionsAndWakeOnEdit(_ surface: ReviewKeySurface) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let session = PreviewSession()
            workspace.previewSession = session
            workspace.previewPresentation.isActive = true
            let commands = ReviewWindowCommandContext()
            commands.revealDetails = {}
            workspace.setWindowCommands(commands, for: .preview)
            let first = photos[0], skipped = photos[2], last = photos[4]
            tab.selection = [first.id]
            try await editCaption("My unfinished caption", for: first, in: workspace)

            @MainActor func right(_ time: TimeInterval, repeating: Bool) throws {
                let key = ReviewKeyEvent(chord: .init(key: "rightArrow"), repeating: repeating, timestamp: time)
                try #require(workspace.routeReviewKey(key, surface: surface, mode: .preview))
            }
            try right(1, repeating: false)
            try #require(tab.focus == photos[1].id)
            #expect(session.navigationKeys.pause == nil)
            try right(1.04, repeating: true)
            try #require(tab.focus == skipped.id)
            let pending = try #require(session.navigationKeys.pause)
            let oldRead = try #require(workspace.focusedMetadataTask)
            try right(1.08, repeating: true)
            #expect(oldRead.isCancelled && pending.isCancelled)
            let finalPause = try #require(session.navigationKeys.pause)
            let snapshot = InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .preview)
            #expect(snapshot.capture == last && snapshot.availableDraft == nil)
            #expect(workspace.editableInspectorCapture(first, in: tab, surfaceMode: .preview) == nil)

            let edit = ReviewKeyEvent(chord: .init(key: "i"), timestamp: 1.09)
            try #require(workspace.routeReviewKey(edit, surface: surface, mode: .preview))
            #expect(finalPause.isCancelled && workspace.captionFocusRequest?.window == .preview)
            await oldRead.value
            await workspace.focusedMetadataTask?.value
            #expect(tab.focus == last.id)
            #expect(workspace.draftStore.existingSession(for: skipped.id) == nil)
            #expect(workspace.inspectorDraft(for: first)?.value.caption == "My unfinished caption")
            #expect(workspace.inspectorDraft(for: last)?.isDirty == false)
            workspace.updateInspectorMetadata(last, in: tab, surfaceMode: .preview) { $0.caption = "Final frame" }
            #expect(workspace.inspectorDraft(for: last)?.value.caption == "Final frame")
        }
    }

    @Test func missedKeyUpStillLoadsTheLastPhotoAndZoomNeverDefersMetadata() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let session = PreviewSession()
            workspace.previewSession = session
            workspace.previewPresentation.isActive = true
            tab.selection = [photos[0].id]
            workspace.publishPreviewTargets()
            @MainActor func arrow(_ time: TimeInterval, repeating: Bool) throws {
                let arrow = ShortcutChord(key: "rightArrow").keyEquivalent
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: time,
                    windowNumber: 0, context: nil, characters: arrow, charactersIgnoringModifiers: arrow,
                    isARepeat: repeating, keyCode: 124))
                try #require(workspace.handleReviewShortcut(event, surfaceMode: .preview))
            }
            try arrow(1, repeating: false)
            try arrow(1.04, repeating: true)
            try #require(session.navigationKeys.pause != nil)
            await workspace.focusedMetadataTask?.value
            #expect(tab.focus == photos[2].id)
            #expect(workspace.inspectorDraft(for: photos[2])?.isDirty == false)

            session.commit(.pixels)
            try arrow(1.08, repeating: true)
            #expect(session.navigationKeys.pause == nil)
            await workspace.focusedMetadataTask?.value
            #expect(tab.focus == photos[4].id)
            #expect(workspace.inspectorDraft(for: photos[4])?.isDirty == false)
        }
    }

    @Test func ordinaryFitStepsDeferAnalysisAndKeepEachDraftWithItsPhoto() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], second = photos[1], third = photos[2]
            tab.selection = [first.id]
            let session = PreviewSession()
            workspace.previewSession = session
            workspace.previewPresentation.isActive = true
            let details = MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .preview)
            try await editCaption("Unsaved first frame", for: first, in: workspace)
            workspace.moveFocus(by: 1, surfaceMode: .preview)
            #expect(tab.previewFocus == second.id)
            workspace.publishPreviewTargets()
            #expect(session.isSteppingFit && !details.defersPhotoAnalysis)
            workspace.moveFocus(by: 1, surfaceMode: .preview)
            #expect(details.defersPhotoAnalysis)
            #expect(!MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid).defersPhotoAnalysis)
            let current = InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .preview)
            #expect(current.capture == third)
            #expect(current.availableDraft?.value.caption == nil)
            #expect(workspace.editableInspectorCapture(first, in: tab, surfaceMode: .preview) == nil)
            #expect(workspace.editableInspectorCapture(third, in: tab, surfaceMode: .preview) == third)
            workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .preview) { $0.caption = "Late edit" }
            try await editCaption("Third frame", for: third, in: workspace)
            try await waitUntil { !session.isSteppingFit }
            #expect(!details.defersPhotoAnalysis)
            #expect(workspace.inspectorDraft(for: third)?.value.caption == "Third frame")
            workspace.moveFocus(by: -1, surfaceMode: .preview)
            workspace.moveFocus(by: -1, surfaceMode: .preview)
            #expect(details.defersPhotoAnalysis)
            #expect(workspace.inspectorDraft(for: first)?.value.caption == "Unsaved first frame")
            session.updateFitNavigation(nil)
            #expect(!details.defersPhotoAnalysis)
        }
    }

    @Test func aPredictedCaptionCannotReplaceANewerDestinationDraft() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], next = photos[1]
            tab.selection = [first.id]
            let empty = try await workspace.metadata.read(next.sidecar)
            try await editCaption("First frame", for: first, in: workspace)
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview)
            // A destination draft can change while the focused read is still in flight.
            try #require(workspace.metadataPending.contains(first.id))
            var value = empty.metadata
            value.caption = "Newer draft"
            let draft = MetadataDraft(capture: next, snapshot: empty,
                                      baseline: empty.metadata, value: value)
            workspace.draftStore.setDraft(draft, for: next.id)
            try await waitUntil { workspace.metadataPending.isEmpty }
            await workspace.focusedMetadataTask?.value
            #expect(tab.focus == next.id)
            #expect(workspace.inspectorDraft(for: next)?.value.caption == "Newer draft")
            #expect(workspace.inspectorDraft(for: next)?.isDirty == true)
            #expect(!FileManager.default.fileExists(atPath: next.sidecar.path))
        }
    }

    @Test(arguments: [false, true])
    func slowCaptionReadAllowsNavigationAndRespectsSubsequentFocus(moveAgain: Bool) async throws {
        func holdReader(_ reader: isolated XMPStore, at gate: HistoryPublishGate) throws {
            try gate.pause()
        }
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], next = photos[1], third = photos[2]
            tab.selection = [first.id]
            try await editCaption("Saved while loading", for: first, in: workspace)
            let gate = HistoryPublishGate()
            defer { gate.resume() }
            gate.arm()
            let reader = Task { try await holdReader(workspace.focusedMetadataReader, at: gate) }
            try await waitUntil { gate.entered }
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview)
            try await waitUntil { tab.focus == next.id && workspace.metadataPending.isEmpty }
            #expect(workspace.inspectorDraft(for: next) == nil)
            #expect(try await workspace.metadata.read(first.sidecar).metadata.caption == "Saved while loading")
            let slowLoad = workspace.focusedMetadataTask
            if moveAgain {
                tab.inspect(third.id)
                workspace.loadFocusedMetadata()
            } else {
                // A cold read must use the sidecar present when the reader runs.
                let outside = XMPStore()
                let empty = try await outside.read(next.sidecar)
                _ = try await outside.apply(XMPPatch(caption: .set("Late edit")), to: next.sidecar,
                                            expected: empty.version)
            }
            gate.resume()
            try await reader.value
            await slowLoad?.value
            await tab.scanTask?.value
            await workspace.focusedMetadataTask?.value
            let destination = try #require(tab.byID[moveAgain ? third.id : next.id])
            #expect(tab.focus == destination.id)
            let draft = try #require(workspace.inspectorDraft(for: destination))
            #expect(!draft.isDirty)
            if moveAgain {
                #expect(workspace.drafts[next.id] == nil)
            } else {
                let disk = try await workspace.metadata.read(next.sidecar)
                #expect(draft.snapshot.version == disk.version)
                #expect(draft.value.caption == "Late edit")
            }
        }
    }

    @Test func cameraReadoutsRespectFileReplacementAndFolderAccess() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let cache = workspace.metadataReads
            let first = photos[0].primary
            let lease = tab.lease
            func request(_ source: PhotoFile, full: Bool) -> MetadataReadCache.CameraRequest {
                .init(source: source, includeImageFacts: full, leaseID: ObjectIdentifier(lease))
            }
            let summary = request(first, full: false)
            let full = request(first, full: true)
            #expect(!summary.covers(full))
            #expect(full.covers(summary))
            let initial = await cache.cameraInfo(for: full, lease: lease)
            #expect(initial[.dimensions] == "8 × 8")
            _ = await cache.cameraInfo(for: request(photos[1].primary, full: true), lease: lease)
            #expect(await cache.cameraInfo(for: summary, lease: lease) == initial)
            #expect(await cache.cameraInfo(for: full, lease: FolderLease(lease.url)) == .empty)
            try testJPEG(red: 0.8).write(to: first.url, options: .atomic)
            #expect(await cache.cameraInfo(for: full, lease: lease) == .empty)
        }
    }

    @Test func metadataPreparationPausesWithCameraDetailsDuringFitNavigation() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let session = PreviewSession()
            workspace.previewSession = session
            let inspector = MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .preview)
            #expect(!MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid).preparesPreviewNeighbors)
            session.updateFitNavigation(PreviewMarkTarget(tab: tab, capture: photos[0]))
            session.updateFitNavigation(PreviewMarkTarget(tab: tab, capture: photos[1]))
            #expect(inspector.preparesPreviewNeighbors)
            session.updateFitNavigation(PreviewMarkTarget(tab: tab, capture: photos[2]))
            // Continuous steps can warrant pausing speculation even when the
            // selected caption still loads immediately.
            #expect(session.navigationKeys.pause == nil)
            #expect(inspector.defersPhotoAnalysis && !inspector.preparesPreviewNeighbors)
            try await waitUntil { inspector.preparesPreviewNeighbors }
            #expect(!inspector.defersPhotoAnalysis)
        }
    }

    @Test func previewSharesOnlyVisibleNeighborsWithCaptionEditing() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], previous = photos[1], current = photos[2], last = photos[4]
            tab.focus = current.id
            tab.selection = [first.id, current.id, last.id]
            let cache = workspace.metadataReads
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: false)
            // Ordinary arrows follow visible frames. The hidden fourth frame is skipped.
            #expect(Set(cache.neighbors.keys) == [previous.id, last.id])
            let next = try #require(cache.neighbors[last.id])
            let dropped = try #require(cache.neighbors[previous.id]?.pending)
            _ = try await next.pending.value
            #expect(workspace.drafts.isEmpty)
            #expect(tab.focus == current.id)
            // Save & Next uses the shortlist. The common read is the very same work.
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: true)
            #expect(Set(cache.neighbors.keys) == [first.id, last.id])
            #expect(cache.neighbors[last.id] === next)
            #expect(dropped.isCancelled)
            tab.inspect(last.id)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            #expect(cache.neighbors[last.id] == nil)
            #expect(workspace.inspectorDraft(for: last)?.isDirty == false)
            #expect(workspace.drafts[previous.id] == nil)
        }
    }

    @Test func preparingMetadataSkipsDraftsAndPendingWrites() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], current = photos[1], next = photos[2]
            tab.selection = [first.id]
            try await editCaption("Still editing", for: first, in: workspace)
            tab.inspect(current.id)
            workspace.marksStore.beginWrite(next.id)
            defer { workspace.marksStore.endWrite(next.id) }
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: false)
            #expect(workspace.metadataReads.neighbors.isEmpty)
            #expect(workspace.inspectorDraft(for: first)?.value.caption == "Still editing")
            #expect(workspace.inspectorDraft(for: first)?.isDirty == true)
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        }
    }

    @Test func previewDiscardsPreparedReadsAfterWritesPriorityOrFolderAccessChanges() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], next = photos[1]
            tab.selection = [first.id]
            let cache = workspace.metadataReads
            @MainActor func prepare() throws {
                workspace.prepareMetadataNeighbors(in: tab, from: first.id, surfaceMode: .preview, editingCaption: false)
                try #require(cache.neighbors[next.id] != nil)
            }
            try prepare()
            workspace.metadataSaves.advance(next.id)
            #expect(cache.take(next, lease: tab.lease, workspace: workspace) == nil)
            try prepare()
            tab.replaceLease(FolderLease(tab.lease.url))
            #expect(cache.take(next, lease: tab.lease, workspace: workspace) == nil)
            try prepare()
            let read = try #require(cache.neighbors[next.id]?.pending)
            workspace.setMetadataReadOrder(.rawJPEGSidecar)
            #expect(cache.neighbors.isEmpty)
            #expect(read.isCancelled)
            await workspace.focusedMetadataTask?.value
        }
    }

    @Test func browsingDetectsAnExternalSidecarWithoutWaitingForFolderEvents() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], next = photos[1]
            tab.selection = [first.id]
            workspace.prepareMetadataNeighbors(in: tab, from: first.id, surfaceMode: .preview, editingCaption: false)
            let read = try #require(workspace.metadataReads.neighbors[next.id]?.pending)
            #expect(try await read.value.values.caption == nil)
            let outside = XMPStore()
            let empty = try await outside.read(next.sidecar)
            _ = try await outside.apply(XMPPatch(caption: .set("Updated outside Slug")), to: next.sidecar,
                                        expected: empty.version)
            tab.inspect(next.id)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            await tab.scanTask?.value
            await workspace.focusedMetadataTask?.value
            let current = try #require(tab.byID[next.id])
            #expect(workspace.inspectorDraft(for: current)?.value.caption == "Updated outside Slug")
            #expect(workspace.inspectorDraft(for: current)?.isDirty == false)
            #expect(tab.focus == next.id)
        }
    }

    @Test(arguments: [1, -1])
    func captionEditorWarmsBothVisibleNeighborsAndChecksForOutsideEdits(direction: Int) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], current = photos[2], last = photos[4]
            tab.selection = [first.id, current.id, photos[3].id, last.id]
            tab.focus = current.id
            try await editCaption("Current caption", for: current, in: workspace)
            workspace.prepareMetadataNeighbors(in: tab, from: current.id, surfaceMode: .preview, editingCaption: true)
            #expect(Set(workspace.metadataReads.neighbors.keys) == [first.id, last.id])
            for photo in [first, last] {
                let read = try #require(workspace.metadataReads.neighbors[photo.id]?.pending)
                let result = try await read.value
                #expect(result.values.caption == nil)
                #expect(workspace.inspectorDraft(for: photo) == nil)
            }
            // Intentionally do not deliver a folder event. The handoff must notice this.
            let destination = direction == 1 ? last : first
            let external = XMPStore()
            let empty = try await external.read(destination.sidecar)
            _ = try await external.apply(XMPPatch(caption: .set("Outside edit")),
                                         to: destination.sidecar, expected: empty.version)
            workspace.saveMetadata(current, advance: true, surfaceMode: .preview, direction: direction)
            try await waitUntil { workspace.metadataPending.isEmpty }
            await workspace.focusedMetadataTask?.value
            await tab.scanTask?.value
            await workspace.focusedMetadataTask?.value
            let updated = try #require(tab.byID[destination.id])
            #expect(tab.focus == destination.id)
            #expect(workspace.inspectorDraft(for: updated)?.value.caption == "Outside edit")
            #expect(try await external.read(destination.sidecar).metadata.caption == "Outside edit")
            #expect(try await external.read(current.sidecar).metadata.caption == "Current caption")
        }
    }

    @Test func imageOnlySaveLetsMeEditTheNextCaptionDuringVerification() async throws {
        let gate = HistoryPublishGate()
        let writer = XMPStore(beforePublish: {}, afterExchange: { try? gate.pause() })
        try await withShortlist(mode: .preview, writeMode: .jpeg, embeddingMetadataWriter: writer) { workspace, tab, photos in
            defer { gate.resume() }
            let first = photos[0], next = photos[1]
            tab.selection = [first.id]
            try await editCaption("Embedded", for: first, in: workspace)
            workspace.prepareMetadataNeighbors(in: tab, from: first.id, surfaceMode: .preview, editingCaption: true)
            var destinations: [String] = []
            gate.arm()
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview) { destinations.append($0) }
            try await waitUntil { gate.entered && tab.focus == next.id && workspace.inspectorDraft(for: next) != nil }
            #expect(destinations == [next.id])
            #expect(workspace.metadataPending.contains(first.id))
            #expect(workspace.drafts[first.id]?.isDirty == true)
            workspace.updateMetadata(next) { $0.caption = "Already typing" }
            gate.resume()
            try await waitUntil { workspace.metadataPending.isEmpty }
            #expect(destinations == [next.id])
            #expect(tab.focus == next.id)
            #expect(workspace.inspectorDraft(for: next)?.value.caption == "Already typing")
            #expect(try await workspace.metadata.readEmbedded(first.primary.url).caption == "Embedded")
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        }
    }

    @Test func failedImageOnlyPublicationRetainsTheDraftWithoutMovingFocusBack() async throws {
        let gate = HistoryPublishGate()
        let writer = XMPStore {
            try gate.pause()
            throw CocoaError(.fileWriteNoPermission)
        }
        try await withShortlist(mode: .preview, writeMode: .jpeg, embeddingMetadataWriter: writer) { workspace, tab, photos in
            defer { gate.resume() }
            let first = photos[0], next = photos[1]
            tab.selection = [first.id]
            let bytes = try Data(contentsOf: first.primary.url)
            try await editCaption("Keep this edit", for: first, in: workspace)
            var sounds = 0
            workspace.reviewActivity.failureSound = { sounds += 1 }
            gate.arm()
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview)
            try await waitUntil { gate.entered && tab.focus == next.id && workspace.inspectorDraft(for: next) != nil }
            workspace.updateMetadata(next) { $0.caption = "Second caption" }
            gate.resume()
            try await waitUntil { workspace.metadataPending.isEmpty }
            #expect(tab.focus == next.id)
            #expect(workspace.inspectorDraft(for: next)?.value.caption == "Second caption")
            #expect(workspace.inspectorDraft(for: first)?.value.caption == "Keep this edit")
            #expect(workspace.inspectorDraft(for: first)?.isDirty == true)
            #expect(workspace.metadataErrors[first.id] != nil)
            #expect(workspace.metadataErrors[next.id] == nil)
            #expect(sounds == 1)
            #expect(workspace.reviewActivity.issueCount == 1)
            let issue = try #require(workspace.reviewActivity.issues.first?.event)
            #expect(issue.severity == .error)
            #expect(issue.affectedPath == first.primary.url.path)
            #expect(try Data(contentsOf: first.primary.url) == bytes)
            let drafts = workspace.drafts
            #expect(drafts[first.id]?.value.caption == "Keep this edit")
            #expect(drafts[next.id]?.value.caption == "Second caption")
        }
    }

    @Test func saveAndNextUsesTheShortlistAtSubmissionEvenIfTheSelectionChanges() async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { workspace, tab, photos in
            let first = photos[0], neighbor = photos[1], selected = photos[2]
            let writer = XMPStore()
            for (photo, text) in [(neighbor, "Neighbor"), (selected, "Selected")] {
                let previous = try await writer.read(photo.sidecar)
                _ = try await writer.apply(XMPPatch(caption: .set(text)), to: photo.sidecar, expected: previous.version)
            }
            for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
                tab.replaceCaptures(batch.captures, complete: true, marks: workspace.marksStore.localSnapshot,
                                    ratings: workspace.ratings)
            }
            tab.selection = [first.id]
            try await editCaption("Source", for: first, in: workspace)
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview)
            #expect(tab.focus == neighbor.id)
            tab.selection = [first.id, selected.id]
            try await waitUntil { workspace.metadataPending.isEmpty }
            await workspace.focusedMetadataTask?.value
            #expect(tab.focus == neighbor.id)
            #expect(tab.selection == [first.id, selected.id])
            #expect(workspace.drafts[neighbor.id]?.value.caption == "Neighbor")
            #expect(try await writer.read(first.sidecar).metadata.caption == "Source")
            #expect(try await writer.read(neighbor.sidecar).metadata.caption == "Neighbor")
            #expect(try await writer.read(selected.sidecar).metadata.caption == "Selected")
        }
    }

    @Test(arguments: [false, true])
    func savesAndSkipsNeighborsThatCannotBeEdited(hasEligibleSelection: Bool) async throws {
        try await withShortlist(mode: .preview) { workspace, tab, original in
            let first = original[0]
            let unselected = original[1]
            let reserved = original[3]
            let pending = original[4]
            let jpeg = try testJPEG()
            for name in ["C.JPEG", "F.JPG", "G.JPG"] {
                try jpeg.write(to: tab.lease.url.appending(path: name))
            }
            var captures: [PhotoCapture] = []
            for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete { captures = batch.captures }
            let ambiguous = captures.filter(\.hasAmbiguousCompanions)
            try #require(ambiguous.count == 2)
            let eligible = try #require(captures.first { $0.filename == "F.JPG" })
            let hidden = try #require(captures.first { $0.filename == "G.JPG" })
            workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: captures.filter { $0 != hidden }.map {
                ($0.id, LocalMark(picked: true))
            }))
            tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            var selection = Set([first.id, reserved.id, pending.id, hidden.id] + ambiguous.map(\.id))
            if hasEligibleSelection { selection.insert(eligible.id) }
            tab.selection = selection
            let reservedPath = reserved.directory.resolvingSymlinksInPath().appendingPathComponent(reserved.filename)
            let reservation = try #require(TransferReservation(
                captureIDs: [CopyDestinations.captureID(for: reservedPath)], kind: .copy
            ))
            workspace.transferWorkflow.reservations = [UUID(): reservation]
            workspace.marksStore.beginWrite(pending.id)
            defer { workspace.marksStore.endWrite(pending.id) }
            try #require(tab.focused == first)
            try #require(tab.visible.contains(unselected) && !tab.visible.contains(hidden))
            try #require(workspace.transferBlock(for: reserved) == reservation.message)

            try await editCaption("Saved before skipping the held frames", for: first, in: workspace)
            let destination = try await saveAndWait(first, in: workspace)

            #expect(destination == (hasEligibleSelection ? eligible.id : nil))
            #expect(tab.focused?.id == (hasEligibleSelection ? eligible.id : first.id))
            #expect(tab.selection == selection)
            #expect(try await workspace.metadata.readEmbedded(first.primary.url).caption == "Saved before skipping the held frames")
            for untouched in captures where untouched != first {
                #expect(!FileManager.default.fileExists(atPath: untouched.sidecar.path))
            }
        }
    }

    @Test(arguments: [ReviewMode.grid, .preview])
    func savesTheLastVisibleSelectWithoutLeavingTheShortlist(_ mode: ReviewMode) async throws {
        try await withShortlist(mode: mode) { workspace, tab, captures in
            let lastSelect = captures[2]
            let hidden = captures[3]
            let laterUnselected = captures[4]
            tab.focus = lastSelect.id
            let selection = tab.selection
            try #require(tab.visible.last == laterUnselected)
            try #require(tab.selection.contains(hidden.id))

            try await editCaption("Last keeper", for: lastSelect, in: workspace)
            let destination = try await saveAndWait(lastSelect, in: workspace)

            #expect(destination == nil)
            #expect(tab.focused?.id == lastSelect.id)
            #expect(tab.selection == selection)
            #expect(workspace.metadataErrors[lastSelect.id] == nil)
            #expect(workspace.drafts[lastSelect.id]?.isDirty == false)
            let saved = try await workspace.metadata.readEmbedded(lastSelect.primary.url)
            #expect(saved.caption == "Last keeper")
            #expect(!FileManager.default.fileExists(atPath: laterUnselected.sidecar.path))
        }
    }

    @Test func aConflictingSidecarKeepsTheDraftWithoutMovingFocusBack() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let next = captures[2]
            let selection = tab.selection
            let writer = XMPStore()
            let missing = try await writer.read(first.sidecar)
            let original = try await writer.apply(
                XMPPatch(caption: .set("Original caption")), to: first.sidecar, expected: missing.version
            )
            try await editCaption("Unsaved correction", for: first, in: workspace)
            try #require(workspace.drafts[first.id]?.snapshot.version == original.version)
            let elsewhere = try await writer.apply(
                XMPPatch(caption: .set("External edit")), to: first.sidecar, expected: original.version
            )
            let beforeSave = try Data(contentsOf: first.sidecar)

            let destination = try await saveAndWait(first, in: workspace)

            #expect(destination == next.id)
            #expect(tab.focused == next)
            #expect(tab.selection == selection)
            #expect(workspace.drafts[first.id]?.value.caption == "Unsaved correction")
            #expect(workspace.drafts[first.id]?.snapshot.version == original.version)
            #expect(workspace.drafts[first.id]?.isDirty == true)
            #expect(workspace.metadataErrors[first.id] == XMPStoreError.conflict.localizedDescription)
            #expect(try Data(contentsOf: first.sidecar) == beforeSave)
            #expect(try await writer.read(first.sidecar) == elsewhere)
            #expect(!FileManager.default.fileExists(atPath: next.sidecar.path))
        }
    }

    @Test func recheckingAConflictPreservesEditsMadeAfterRequestingIt() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let external = try await createConflictingCaptionDraft(for: first, in: workspace)
            let recheck = try #require(workspace.recheckMetadataVersion(first))
            workspace.updateMetadata(first) {
                $0.caption = "Latest draft correction"
                $0.headline = "New draft headline"
            }

            await recheck.value

            let rebased = try #require(workspace.drafts[first.id])
            #expect(rebased.snapshot == external)
            #expect(rebased.baseline.caption == "External caption")
            #expect(rebased.value.caption == "Latest draft correction")
            #expect(rebased.value.headline == "New draft headline")
            #expect(rebased.value.credit == "External credit")
            #expect(workspace.ratings[first.id] == 4)
            #expect(rebased.isDirty)
            #expect(workspace.metadataErrors[first.id] == nil)
            #expect(tab.focused == first)
            #expect(try await workspace.metadata.read(first.sidecar) == external)

            let next = try await saveAndWait(first, in: workspace)
            let saved = try await workspace.metadata.read(first.sidecar)
            #expect(next == captures[2].id)
            #expect(saved.metadata.caption == "Latest draft correction")
            #expect(saved.metadata.headline == "New draft headline")
            #expect(saved.metadata.credit == "External credit")
            #expect(saved.metadata.rating == 4)
        }
    }

    @Test func recheckingAConflictCannotRestoreADraftDiscardedByReload() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let external = try await createConflictingCaptionDraft(for: first, in: workspace)
            let recheck = try #require(workspace.recheckMetadataVersion(first))
            workspace.reloadMetadata(first)

            await recheck.value
            await workspace.focusedMetadataTask?.value

            let reloaded = try #require(workspace.drafts[first.id])
            #expect(reloaded.snapshot == external)
            #expect(reloaded.value.caption == "External caption")
            #expect(reloaded.value.credit == "External credit")
            #expect(!reloaded.isDirty)
            #expect(workspace.metadataErrors[first.id] == nil)
            #expect(tab.focused == first)
            #expect(try await workspace.metadata.read(first.sidecar) == external)
        }
    }

    @Test(arguments: [false, true])
    func replacingThePhotoKeepsItsOldDraftOffTheReplacement(paired: Bool) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar, paired: paired) { workspace, tab, captures in
            let original = captures[0]
            let jpeg = try #require(original.raster)
            // A replacement does not inherit the former image’s pick.
            tab.scope = .all
            let oldCaption = "Draft for the original photo"
            try await editCaption(oldCaption, for: original, in: workspace)
            let replacementBytes = try testJPEG(red: 0.9)
            try #require(try Data(contentsOf: jpeg.url) != replacementBytes)
            try replacementBytes.write(to: jpeg.url, options: .atomic)
            workspace.refresh()
            let scan = try #require(tab.scanTask)
            await scan.value

            // A new image can lose focus along with its former mark. Exercise
            // the old draft against the actual replacement, even in that case.
            let replacement = try #require(tab.byID[original.id])
            tab.choose(replacement.id, extending: false, toggling: false)
            try #require(tab.focused == replacement)
            try #require(replacement.primary.url == original.primary.url)
            try #require(replacement.raster?.revision != jpeg.revision)
            #expect((replacement.primary == original.primary) == paired)
            #expect(workspace.inspectorDraft(for: replacement) == nil)
            #expect(!workspace.metadataSaveAction(in: .preview, displayed: replacement).isEnabled)
            #expect(!workspace.canCopyEditorialMetadata(from: replacement))
            var advanced = false
            workspace.saveMetadata(replacement, advance: true) { _ in advanced = true }
            try await waitUntil { !workspace.metadataPending.contains(replacement.id) }

            #expect(!advanced)
            #expect(tab.focused == replacement)
            #expect(workspace.metadataErrors[replacement.id] == XMPStoreError.sourceChanged.localizedDescription)
            #expect(workspace.drafts[replacement.id]?.value.caption == oldCaption)
            #expect(workspace.drafts[replacement.id]?.isDirty == true)
            #expect(!FileManager.default.fileExists(atPath: replacement.sidecar.path))

            await workspace.recheckMetadataVersion(replacement)?.value

            #expect(workspace.metadataErrors[replacement.id] == XMPStoreError.sourceChanged.localizedDescription)
            #expect(workspace.drafts[replacement.id]?.value.caption == oldCaption)
            #expect(workspace.drafts[replacement.id]?.isDirty == true)
            #expect(!FileManager.default.fileExists(atPath: replacement.sidecar.path))

            workspace.reloadMetadata(replacement)
            await workspace.focusedMetadataTask?.value
            let reloaded = try #require(workspace.drafts[replacement.id])
            #expect(reloaded.value.caption == nil)
            #expect(!reloaded.isDirty)
            #expect(workspace.metadataErrors[replacement.id] == nil)
            try await editCaption("Caption for the replacement", for: replacement, in: workspace)
            _ = try await saveAndWait(replacement, in: workspace)
            #expect(try await workspace.metadata.read(replacement.sidecar).metadata.caption == "Caption for the replacement")
            #expect(try Data(contentsOf: jpeg.url) == replacementBytes)
        }
    }

    @Test func verifiedJPEGMarkKeepsTheDraftOnItsRAWPair() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecarAndJPEG, paired: true) { workspace, tab, captures in
            let original = captures[0]
            tab.selection = [original.id]
            try await editCaption("Still editing", for: original, in: workspace)
            try await #require(workspace.rate(4, surfaceMode: .grid)).value
            let updated = try #require(tab.byID[original.id])
            try #require(updated.primary == original.primary && updated.raster != original.raster)
            #expect(workspace.inspectorDraft(for: updated)?.value.caption == "Still editing")
            workspace.saveMetadata(updated)
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(updated.sidecar)
            #expect(saved.metadata.caption == "Still editing" && saved.metadata.rating == 4)
            #expect(workspace.drafts[original.id]?.isDirty == false)
        }
    }

    @Test func namedBatchDoesNotReplaceTheCurrentTemplate() async throws {
        try await withShortlist(mode: .preview) { workspace, _, captures in
            let current = CaptionTemplate(caption: "Current caption")
            let named = CaptionTemplate(caption: "Named job caption")
            #expect(workspace.saveCurrentCaptionTemplate(current))
            let preset = try workspace.saveNamedCaptionTemplate(named, named: "Concert")
            let approved = Set(workspace.currentSelection.map(\.id))
            try #require(approved == [captures[0].id, captures[2].id])

            let execution = try workspace.startBatchTemplate(preset.template)
            await execution.waitForCompletion()
            #expect(execution.result?.isSuccessful == true)
            #expect(workspace.templateLibrary.current == current)
            #expect(try workspace.templateLibrary.resolveCaptionTemplate(id: preset.id) == named)
            for capture in captures {
                let caption = try await workspace.metadata.readEmbedded(capture.primary.url).caption
                #expect(caption == (approved.contains(capture.id) ? "Named job caption" : nil))
            }
        }
    }

    @Test func templateRequiresTheApprovedTabAndMembership() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let intervening = captures[1]
            let next = captures[2]
            let hidden = captures[3]
            let selection = tab.selection
            let approved = Set(workspace.currentSelection.map(\.id))
            try #require(approved == [first.id, next.id])
            let previousTemplate = CaptionTemplate(caption: "Previously saved template")
            #expect(workspace.saveCurrentCaptionTemplate(previousTemplate))
            await workspace.writeTask?.value
            let words = ["Washington, D.C.", "music; performance"]
            let people = ["Person, with comma", "Another person"]
            let stagedTemplate = try CaptionTemplate(importing: XMPPatch(
                rating: .set(0), label: .set("Night desk"), caption: .set("\nDesk note."), captionPlacement: .append,
                keywords: .replace(words), credit: .clear, iptc: [
                    .jobIdentifier: .set(.text("Desk assignment")),
                    .photoMechanicColorClass: .set(.text("3")),
                    .photoMechanicTag: .set(.text("False"))
                ],
                iptcAppends: [.personsShown: .list(people)]
            ))

            let review = try await workspace.prepareBatchTemplate(stagedTemplate)
            let otherTab = ReviewTab(lease: tab.lease)
            workspace.folderTabs.append(otherTab)
            workspace.folderTabs.activate(otherTab.id)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.applyBatchTemplate(review) }
            #expect(workspace.metadataPending.isEmpty)
            #expect(workspace.writeTask == nil)
            #expect(workspace.templateLibrary.current == previousTemplate)

            workspace.folderTabs.activate(tab.id)
            tab.selection = [first.id, intervening.id, hidden.id]
            try #require(workspace.currentSelection.count == approved.count)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.applyBatchTemplate(review) }
            #expect(workspace.metadataPending.isEmpty)
            #expect(workspace.writeTask == nil)
            #expect(workspace.templateLibrary.current == previousTemplate)
            #expect(captures.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })

            for (capture, previousCaption) in [(first, "First caption"), (next, "Next caption")] {
                let prior = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(XMPPatch(
                    caption: .set(previousCaption), credit: .set("Old credit"),
                    iptc: [.personsShown: .set(.list([previousCaption]))]
                ), to: capture.sidecar, expected: prior.version)
            }
            tab.selection = selection
            for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete {
                tab.replaceCaptures(batch.captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
            }
            let execution = try workspace.startBatchTemplate(stagedTemplate)
            try #require(workspace.metadataPending == approved)
            #expect(workspace.templateLibrary.current == previousTemplate)
            await execution.waitForCompletion()
            #expect(execution.result?.isSuccessful == true)
            #expect(workspace.saveCurrentCaptionTemplate(stagedTemplate))
            #expect(workspace.templateLibrary.current == stagedTemplate)
            await workspace.writeTask?.value
            await workspace.focusedMetadataTask?.value
            for capture in [first, next] {
                let metadata = try await workspace.metadata.read(capture.sidecar).metadata
                #expect(metadata.iptc[.jobIdentifier] == .text("Desk assignment"))
                let previousPerson = capture.id == first.id ? "First caption" : "Next caption"
                #expect(metadata.iptc[.personsShown] == .list([previousPerson] + people))
                #expect(metadata.caption == (capture.id == first.id ? "First caption\nDesk note." : "Next caption\nDesk note."))
                #expect(metadata.keywords == ["Washington", "D.C.", "music; performance"])
                #expect(metadata.credit == "")
                #expect(metadata.rating == 0)
                #expect(metadata.label == "Night desk")
                #expect(metadata.iptc[.photoMechanicColorClass] == .text("3"))
                #expect(metadata.iptc[.photoMechanicTag] == .text("False"))
                #expect(workspace.marksStore.localSnapshot[capture.id]?.picked == true)
                #expect(workspace.ratings[capture.id] == 0)
                #expect(workspace.reviewLabels[capture.id]?.portable == "Night desk")
            }
            #expect(!FileManager.default.fileExists(atPath: intervening.sidecar.path))
            #expect(!FileManager.default.fileExists(atPath: hidden.sidecar.path))
        }
    }

    @Test func editingTheXMPLabelKeepsSaveAndNextOnTheVisibleShortlist() async throws {
        try await withShortlist(mode: .preview) { workspace, tab, captures in
            let first = captures[0]
            let unselected = captures[1]
            let next = captures[2]
            let selection = tab.selection
            for capture in captures {
                let prior = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(XMPPatch(label: .set("Blue")),
                                                       to: capture.sidecar, expected: prior.version)
                workspace.marksStore.setLabel(KnownLabel(portable: "Blue"), for: capture.id)
            }
            tab.enabledColors = [.blue]
            tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings,
                              labels: workspace.reviewLabels)
            try #require(tab.visible.prefix(3).map(\.id) == [first.id, unselected.id, next.id])
            workspace.loadFocusedMetadata(force: true)
            await workspace.focusedMetadataTask?.value
            try #require(workspace.drafts[first.id]?.value.label == "Blue")

            workspace.updateMetadata(first) { $0.label = "Night desk" }
            let destination = try await saveAndWait(first, in: workspace)

            #expect(destination == next.id)
            #expect(tab.focus == next.id)
            #expect(tab.position[first.id] == nil)
            #expect(tab.position[unselected.id] != nil)
            #expect(tab.selection == selection.subtracting([first.id]))
            #expect(workspace.reviewLabels[first.id]?.portable == "Night desk")
        }
    }

    @Test func captionsAndPreservesAConflictWhileAnIngestIsPublishing() async throws {
        let ingestWaiting = OSAllocatedUnfairLock(initialState: false)
        let resumeIngest = DispatchSemaphore(value: 0)
        try await withShortlist(
            mode: .preview, writeMode: .sidecar,
            transferFault: { _, checkpoint in
                guard case .beforePublish = checkpoint else { return }
                ingestWaiting.withLock { $0 = true }
                guard resumeIngest.wait(timeout: .now() + .seconds(15)) == .success else {
                    throw FileOperationError.journal("The caption test did not resume the ingest.")
                }
            }
        ) { workspace, tab, captures in
            let root = tab.lease.url.deletingLastPathComponent()
            let source = root.appending(path: "Card", directoryHint: .isDirectory)
            let primary = root.appending(path: "Ingest", directoryHint: .isDirectory)
            let manager = FileManager.default
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: primary, withIntermediateDirectories: true)
            let incoming = source.appending(path: "Incoming.JPG")
            let incomingBytes = try testJPEG()
            try incomingBytes.write(to: incoming)

            let operations = try #require(workspace.operations)
            let ingest = IngestDraft()
            ingest.source = FolderLease(source)
            ingest.primary = FolderLease(primary)
            let plan = try await operations.previewCopy(groups: [[incoming]], primary: primary)
            workspace.startConfirmedTransfer(ingest, job: plan)
            let transfer = try #require(workspace.transferTask)

            let captioning: Result<Void, any Error>
            do {
                try await waitUntil { ingestWaiting.withLock { $0 } }
                try #require(workspace.runningTransfer)
                let first = captures[0]
                let next = captures[2]
                let selection = tab.selection
                let template = CaptionTemplate(caption: "Caption from shortlist template")
                let execution = try workspace.startBatchTemplate(template)
                try #require(workspace.metadataPending == [first.id, next.id])
                await execution.waitForCompletion()
                #expect(execution.result?.isSuccessful == true)
                await workspace.focusedMetadataTask?.value
                let firstPacket = try await workspace.metadata.read(first.sidecar)
                let nextPacket = try await workspace.metadata.read(next.sidecar)
                #expect(firstPacket.metadata.caption == "Caption from shortlist template")
                #expect(nextPacket.metadata.caption == "Caption from shortlist template")
                for index in [1, 3, 4] {
                    #expect(!manager.fileExists(atPath: captures[index].sidecar.path))
                }

                let updatedFirst = try #require(tab.byID[first.id])
                try await editCaption("Revised first keeper", for: updatedFirst, in: workspace)
                let destination = try await saveAndWait(updatedFirst, in: workspace)
                #expect(destination == next.id)
                #expect(tab.selection == selection)
                let updatedNext = try #require(tab.focused)
                try #require(updatedNext.id == next.id)
                #expect(try await workspace.metadata.read(first.sidecar).metadata.caption == "Revised first keeper")

                try await editCaption("My draft for the second keeper", for: updatedNext, in: workspace)
                let external = XMPStore()
                let elsewhere = try await external.apply(
                    XMPPatch(caption: .set("External correction")), to: next.sidecar, expected: nextPacket.version
                )
                let interveningBytes = try Data(contentsOf: next.sidecar)
                let conflictedDestination = try await saveAndWait(updatedNext, in: workspace)

                #expect(conflictedDestination == nil)
                #expect(workspace.runningTransfer)
                #expect(tab.focused?.id == next.id)
                #expect(tab.selection == selection)
                #expect(workspace.drafts[next.id]?.value.caption == "My draft for the second keeper")
                #expect(workspace.drafts[next.id]?.isDirty == true)
                #expect(workspace.metadataErrors[next.id] == XMPStoreError.conflict.localizedDescription)
                #expect(try Data(contentsOf: next.sidecar) == interveningBytes)
                #expect(try await external.read(next.sidecar) == elsewhere)
                captioning = .success(())
            } catch {
                captioning = .failure(error)
            }

            resumeIngest.signal()
            await transfer.value
            await workspace.writeTask?.value
            await workspace.historyTask?.value
            for openTab in workspace.tabs { await openTab.scanTask?.value }
            await workspace.focusedMetadataTask?.value
            try captioning.get()
            #expect(workspace.currentJob?.isComplete == true)
            #expect(try Data(contentsOf: primary.appending(path: incoming.lastPathComponent)) == incomingBytes)
            #expect(try Data(contentsOf: incoming) == incomingBytes)
        }
    }

    @Test(arguments: [false, true])
    func closingThePrimaryAfterFirstVerificationDoesNotReopenIt(primaryAlreadyOpen: Bool) async throws {
        let ingestWaiting = OSAllocatedUnfairLock(initialState: false)
        let resumeIngest = DispatchSemaphore(value: 0)
        try await withShortlist(mode: .grid, transferFault: { item, checkpoint in
            guard item.group == 1, case .beforePublish = checkpoint else { return }
            ingestWaiting.withLock { $0 = true }
            guard resumeIngest.wait(timeout: .now() + .seconds(15)) == .success else {
                throw FileOperationError.journal("The primary tab test did not resume the ingest.")
            }
        }) { workspace, review, captures in
            let primary = review.lease.url.deletingLastPathComponent().appending(path: "Ingest", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
            let lease = FolderLease(primary)
            let selected = review.selection
            let groups = captures.prefix(2).map { [$0.primary.url] }
            let operations = try #require(workspace.operations)
            let preview = try await operations.previewIngest(groups: groups.map { IngestGroup(files: $0) }, primary: primary)
            let plan = try await operations.confirmIngest(preview)
            let firstItemID = try #require(plan.items.first?.id)
            let activation = workspace.ingestTabActivationRevision
            if primaryAlreadyOpen {
                // A folder choice after Start takes priority over the first output.
                workspace.addTab(lease)
                workspace.activate(review)
            }
            try workspace.launchConfirmedIngest(plan, sources: [review.lease], primary: lease, backup: nil,
                                                activationRevision: activation)
            let transfer = try #require(workspace.transferTask)

            let whilePaused: Result<Void, any Error>
            do {
                try await waitUntil {
                    ingestWaiting.withLock { $0 }
                        && workspace.runningTransferItems[firstItemID]?.status == .complete
                        && workspace.tabs.contains { $0.lease.url == lease.url }
                }
                let primaryTab = try #require(workspace.tabs.first { $0.lease.url == lease.url })
                #expect(workspace.activeTab === (primaryAlreadyOpen ? review : primaryTab))
                workspace.close(primaryTab)
                if !primaryAlreadyOpen {
                    // Close Folder clears the single browser. The user can explicitly return to
                    // the review root; later ingest publications must not reopen the closed output.
                    #expect(workspace.activeTab == nil)
                    #expect(workspace.browser.current == nil)
                    #expect(workspace.browser.backHistory.isEmpty && workspace.browser.forwardHistory.isEmpty)
                    workspace.activate(review)
                }
                workspace.moveFocus(by: 1)
                #expect(review.focused == captures[1])
                #expect(review.selection == selected)
                whilePaused = .success(())
            } catch {
                whilePaused = .failure(error)
            }

            resumeIngest.signal()
            await transfer.value
            await workspace.historyTask?.value
            try whilePaused.get()
            #expect(workspace.currentJob?.isComplete == true)
            #expect(!workspace.tabs.contains { $0.lease.url == lease.url })
            #expect(workspace.activeTab === review)
            #expect(review.focused == captures[1])
            #expect(review.selection == selected)
            for capture in captures.prefix(2) {
                let copied = primary.appending(path: capture.primary.url.lastPathComponent)
                #expect(try Data(contentsOf: copied) == Data(contentsOf: capture.primary.url))
            }
        }
    }

    @Test func undoAndRedoRestoreTheExactJPEGAndSidecarBytes() async throws {
        let policy = MetadataWritePolicy(embedsDevelopedImage: true, embedsRAW: false)
        try await withShortlist(mode: .grid, writeMode: policy, paired: true) { workspace, tab, captions in
            let photo = captions[0]
            let original = try Data(contentsOf: photo.raster!.url)
            try await editCaption("A verified caption", for: photo, in: workspace)
            workspace.saveMetadata(photo)
            await workspace.metadataSaves.write(for: photo.id)?.value
            let writtenJPEG = try Data(contentsOf: photo.raster!.url)
            let writtenSidecar = try Data(contentsOf: photo.sidecar)
            #expect(writtenJPEG != original)
            let writtenCaption = try await workspace.metadata.read(photo.sidecar).metadata.caption
            #expect(writtenCaption == "A verified caption")
            #expect(workspace.reviewUndoHistory.next(.undo)?.settled == true)

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Undid caption edit")
            #expect(try Data(contentsOf: photo.raster!.url) == original)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(tab.byID[photo.id]?.files.count == 2)
            #expect(workspace.drafts[photo.id]?.value.caption == nil)

            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Redid caption edit")
            #expect(try Data(contentsOf: photo.raster!.url) == writtenJPEG)
            #expect(try Data(contentsOf: photo.sidecar) == writtenSidecar)
            #expect(workspace.drafts[photo.id]?.value.caption == "A verified caption")
        }
    }

    @Test func undoQueuesBehindAutosaveAndKeepsNewerNavigation() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = []
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Waiting to save" }
            #expect(workspace.hasScheduledMetadataAutosave(for: photo))

            workspace.runReviewHistory(.undo)
            tab.focus = captures[2].id
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Undid caption edit")
            #expect(tab.focus == captures[2].id)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)

            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            let restoredCaption = try await workspace.metadata.readEmbedded(photo.primary.url).caption
            #expect(restoredCaption == "Waiting to save")
        }
    }

    @Test func blockedSaveAndNextRetainsBothDraftsAndUndoesOnlyTheSecondCaption() async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .preview, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, photos in
            defer { gate.resume() }
            let first = photos[0], second = photos[1]
            tab.selection = [first.id]
            try await editCaption("First caption", for: first, in: workspace)
            gate.arm()
            workspace.saveMetadata(first, advance: true, surfaceMode: .preview)
            try await waitUntil { gate.entered && tab.focus == second.id && workspace.inspectorDraft(for: second) != nil }
            workspace.updateInspectorMetadata(second, in: tab, surfaceMode: .preview) { $0.caption = "Second caption" }
            workspace.saveMetadata(second, advance: true, surfaceMode: .preview)
            try await waitUntil { tab.focus == photos[2].id }
            let drafts = workspace.drafts
            #expect(drafts[first.id]?.value.caption == "First caption")
            #expect(drafts[second.id]?.value.caption == "Second caption")
            #expect(!FileManager.default.fileExists(atPath: second.sidecar.path))

            gate.resume()
            try await waitUntil { workspace.metadataPending.isEmpty }
            let firstBytes = try Data(contentsOf: first.sidecar)
            let secondBytes = try Data(contentsOf: second.sidecar)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: first.sidecar) == firstBytes)
            #expect(!FileManager.default.fileExists(atPath: second.sidecar.path))
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: second.sidecar) == secondBytes)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.caption == "Second caption")
        }
    }

    @Test func undoChoosesTheNewestCaptionWhenTwoAutosavesOverlap() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = []
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "First caption" }
            workspace.saveMetadata(photo)
            #expect(workspace.metadataPending.contains(photo.id))

            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Second caption" }
            let secondEdit = try #require(workspace.reviewUndoHistory.next(.undo))
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            let undone = try await workspace.metadata.readEmbedded(photo.primary.url)
            #expect(undone.caption == "First caption")
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
            #expect(!workspace.hasScheduledMetadataAutosave(for: photo))
            #expect(workspace.reviewUndoHistory.next(.redo)?.id == secondEdit.id)

            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            let redone = try await workspace.metadata.readEmbedded(photo.primary.url)
            #expect(redone.caption == "Second caption")
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecar, .sidecarAndJPEG, .jpeg])
    func inspectorEditsWaitForAnInFlightRatingWrite(_ policy: MetadataWritePolicy) async throws {
        let gate = HistoryPublishGate()
        let writer = XMPStore(beforePublish: gate.pause)
        try await withShortlist(mode: .grid, writeMode: policy,
                                metadataWriter: policy == .sidecar ? writer : XMPStore(),
                                embeddingMetadataWriter: policy.embedsDevelopedImage ? writer : XMPStore(qos: .utility)) { workspace, tab, captures in
            defer { gate.resume() }
            let photo = captures[0]
            tab.selection = [photo.id]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            try #require(workspace.inspectorDraft(for: photo) != nil)

            gate.arm()
            let ratingWrite = try #require(workspace.rate(4, surfaceMode: .grid))
            try await waitUntil { gate.entered }
            let inspector = InspectorPresentationSnapshot(workspace: workspace, tab: tab)
            let current = try #require(inspector.capture)
            #expect(inspector.pending)
            #expect(workspace.reviewWarning(in: .contactSheet) == nil)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
            let progress = workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.workflow == .saveMetadata }
            #expect(progress.map(\.message) == [current.filename])
            #expect(!workspace.hasScheduledMetadataAutosave(for: current))
            #expect(inspector.availableDraft != nil)

            workspace.updateInspectorMetadata(current, in: tab, surfaceMode: .grid) {
                $0.caption = "Caption typed during the rating save"
                $0.headline = "New headline"
                $0.label = "Blue"
                $0.iptc[.city] = .text("Cambridge")
            }
            workspace.updateInspectorKeywords(#""Cambridge, MA", portrait"#, in: current, tab: tab, surfaceMode: .grid)
            try #require(workspace.hasScheduledMetadataAutosave(for: current))
            workspace.finishMetadataAutosave(for: photo.id)
            let before = try await XMPStore().readReviewMetadata(for: current).values
            #expect(before.caption == nil)
            #expect(before.keywords.isEmpty)

            gate.resume()
            await ratingWrite.value
            await workspace.metadataSaves.write(for: photo.id)?.value
            let savedCapture = try #require(tab.byID[photo.id])
            let saved = try await workspace.metadata.readReviewMetadata(for: savedCapture).values
            #expect(saved.rating == 4)
            #expect(saved.caption == "Caption typed during the rating save")
            #expect(saved.headline == "New headline")
            #expect(saved.label == "Blue")
            #expect(saved.keywords == ["Cambridge, MA", "portrait"])
            #expect(saved.iptc[.city] == .text("Cambridge"))
            #expect(workspace.inspectorDraft(for: savedCapture)?.isDirty == false)
        }
    }

    @Test(arguments: [false, true])
    func debouncedCaptionPublishesBeforeRatingAndUndoesInReverse(_ undoWhileRatingIsPending: Bool) async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .grid, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, captures in
            defer { gate.resume() }
            let photo = captures[0]
            tab.selection = [photo.id]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Debounced caption" }
            try #require(workspace.hasScheduledMetadataAutosave(for: photo))

            gate.arm()
            let rating = try #require(workspace.rate(4, surfaceMode: .grid))
            try await waitUntil { gate.entered }
            if undoWhileRatingIsPending { workspace.runReviewHistory(.undo) }
            else { workspace.finishMetadataAutosave(for: photo.id) }
            gate.resume()
            await rating.value
            await workspace.metadataSaves.write(for: photo.id)?.value
            if !undoWhileRatingIsPending { workspace.runReviewHistory(.undo) }
            await workspace.reviewUndoTask?.value

            let afterRatingUndo = try await workspace.metadata.read(photo.sidecar)
            #expect(afterRatingUndo.metadata.rating == nil)
            #expect(afterRatingUndo.metadata.caption == "Debounced caption")
            #expect(workspace.reviewStatusMessage.text == "Undid rating change")
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            let afterRedo = try await workspace.metadata.read(photo.sidecar)
            #expect(afterRedo.metadata.rating == 4)
            #expect(afterRedo.metadata.caption == "Debounced caption")
        }
    }

    @Test func metadataScopeSurvivesWhenEveryFileReceiptSpillsToDisk() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let capture = captures[0]
            let history = ReviewUndoHistory(byteLimit: 1_024)
            let recorder = MetadataChangeRecorder(budget: history.budget)
            let action = ReviewHistoryAction(name: "Caption", leases: [tab.lease],
                                             targets: [capture.id], recorder: recorder)
            history.begin(action)
            action.metadataCaptures = [capture]
            history.reserveMetadataScope(for: action)
            #expect(history.budget.retainedBytes == history.budget.limit)
            let plan = try await workspace.metadata.planCaptureWrite(
                .init(caption: .set("Press box")), to: capture, policy: .sidecar
            )
            _ = try await workspace.metadata.applyCaptureSidecar(plan, recordingChanges: recorder)
            let change = try #require(recorder.takeChanges().first)
            #expect(change.byteCount == 0)
            history.finish(action, with: .metadata(files: [change], labels: []))
            #expect(history.next(.undo) === action)
            #expect(action.effect != nil)
            _ = try await workspace.metadata.restoreHistoryChange(change, direction: .undo)
            #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        }
    }

    @Test func oversizedCaptureScopeRejectsTheFirstWriteBeforePublication() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let capture = captures[0]
            let history = ReviewUndoHistory(byteLimit: 128)
            let recorder = MetadataChangeRecorder(budget: history.budget)
            let action = ReviewHistoryAction(name: "Caption", leases: [tab.lease],
                                             targets: [capture.id], recorder: recorder)
            history.begin(action)
            action.metadataCaptures = [capture]
            history.reserveMetadataScope(for: action)
            #expect(recorder.capacityExceeded)
            let plan = try await workspace.metadata.planCaptureWrite(
                .init(caption: .set("Press box")), to: capture, policy: .sidecar
            )
            do {
                _ = try await workspace.metadata.applyCaptureSidecar(plan, recordingChanges: recorder)
                Issue.record("The sidecar was written without room for the Undo entry.")
            } catch let failure as XMPSidecarWriteFailure {
                #expect(failure.publication == .notPublished)
                #expect(failure.underlyingError as? XMPStoreError == .tooLarge)
            }
            #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        }
    }

    @Test func historyBudgetDropsDependentEntriesWhenAnActionIsTooLarge() async throws {
        try await withShortlist(mode: .grid) { _, tab, captures in
            let affected = ReviewLocalLabelChange(id: captures[0].id, before: .red, after: .none)
            let unrelated = ReviewLocalLabelChange(id: captures[1].id, before: .red, after: .none)
            let small = ReviewHistoryEffect.metadata(files: [], labels: [affected])
            let other = ReviewHistoryEffect.metadata(files: [], labels: [unrelated])
            let history = ReviewUndoHistory(byteLimit: small.overhead + other.overhead)
            @MainActor func add(_ effects: [ReviewLocalLabelChange]) -> ReviewHistoryAction {
                let action = ReviewHistoryAction(name: "Labels", leases: [tab.lease], targets: Set(effects.map(\.id)),
                                                 recorder: MetadataChangeRecorder(budget: history.budget))
                history.begin(action)
                history.finish(action, with: .metadata(files: [], labels: effects))
                return action
            }
            let old = add([affected])
            let safe = add([unrelated])
            let oversized = add([affected, affected, affected])
            #expect(old.effect == nil && oversized.effect == nil)
            #expect(history.next(.undo) === safe)
            #expect(history.budget.retainedBytes == other.overhead)
        }
    }

    @Test func historyBudgetMakesRoomAfterAReceiptIsSkipped() async throws {
        try await withShortlist(mode: .grid) { _, tab, captures in
            let olderCapture = captures[0]
            let history = ReviewUndoHistory(byteLimit: 640)
            let older = ReviewHistoryAction(name: "Tag", leases: [tab.lease], targets: [olderCapture.id],
                                            recorder: MetadataChangeRecorder(budget: history.budget))
            history.begin(older)
            history.finish(older, with: .metadata(files: [], labels: [.init(id: olderCapture.id, before: .red, after: .none)]))
            let recorder = MetadataChangeRecorder(budget: .init(limit: 0, spillLimit: 0))
            let skipped = ReviewHistoryAction(name: "Caption", leases: [tab.lease], targets: [captures[1].id], recorder: recorder)
            history.begin(skipped)
            let bytes = Data([1, 2, 3])
            #expect(recorder.prepare(from: nil, to: bytes) == nil)
            try #require(recorder.capacityExceeded)
            history.finish(skipped, with: nil, historyBoundary: true)
            #expect(history.next(.undo) == nil)
            #expect(history.budget.retainedBytes == 0)
            let later = MetadataChangeRecorder(budget: history.budget)
            #expect(later.prepare(from: nil, to: bytes) != nil)
        }
    }

    @Test func appKitKeepsUnsubmittedTypingNativeAndSharesSavedHistoryAcrossWindows() async throws {
        _ = NSApplication.shared
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = [photo.id]
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            let preview = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 320, height: 200),
                                   styleMask: [.titled], backing: .buffered, defer: false)
            let sheet = NSWindow(contentRect: preview.frame, styleMask: [.titled], backing: .buffered, defer: false)
            preview.isReleasedWhenClosed = false
            sheet.isReleasedWhenClosed = false
            defer {
                workspace.windowRouter.register(nil, as: .preview)
                workspace.windowRouter.register(nil, as: .contactSheet)
                preview.close()
                sheet.close()
            }
            workspace.windowRouter.register(preview, as: .preview)
            workspace.windowRouter.register(sheet, as: .contactSheet)
            let editor = NSTextView(frame: preview.contentView!.bounds)
            editor.allowsUndo = true
            let updates = CaptionHistoryObserver { value in
                guard let current = tab.focused else { return }
                workspace.updateInspectorMetadata(current, in: tab, surfaceMode: .preview) { $0.caption = value.isEmpty ? nil : value }
            }
            editor.delegate = updates
            preview.contentView?.addSubview(editor)
            let field = ReviewFieldIdentity.metadata(.caption)
            let focus = workspace.focusCoordinator(for: .preview)
            let owner = UUID()
            focus.register(field, owner: owner, order: [0], focus: {})
            focus.attach(editor, to: field, owner: owner)
            try #require(preview.makeFirstResponder(editor))
            editor.insertText("A caption", replacementRange: NSRange(location: 0, length: 0))
            editor.breakUndoCoalescing()
            #expect(editor.string == "A caption")
            #expect(workspace.drafts[photo.id]?.value.caption == "A caption")
            #expect(!workspace.usesWorkspaceHistory(.undo, in: preview))

            #expect(workspace.handleReviewHistoryShortcut(.undo, in: preview))
            #expect(editor.string.isEmpty)
            #expect(workspace.reviewUndoTask == nil)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))

            #expect(workspace.handleReviewHistoryShortcut(.redo, in: preview))
            #expect(editor.string == "A caption")
            workspace.saveMetadata(photo)
            await workspace.metadataSaves.write(for: photo.id)?.value
            editor.breakUndoCoalescing()
            editor.insertText(" with unsaved words", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            editor.breakUndoCoalescing()
            try #require(workspace.drafts[photo.id]?.value.caption == "A caption with unsaved words")
            #expect(workspace.handleReviewHistoryShortcut(.undo, in: preview))
            #expect(editor.string == "A caption")
            #expect(editor.undoManager?.canRedo == true)
            // Deliver the edit notification the Inspector's SwiftUI text binding observes.
            editor.didChangeText()
            #expect(!workspace.usesWorkspaceHistory(.redo, in: preview))
            let restoredDraft = try #require(workspace.drafts[photo.id])
            #expect(restoredDraft.value.caption == "A caption")
            #expect(restoredDraft.baseline.caption == "A caption")
            #expect(!restoredDraft.isDirty)

            #expect(workspace.usesWorkspaceHistory(.undo, in: preview))
            #expect(workspace.handleReviewHistoryShortcut(.undo, in: preview))
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(workspace.reviewStatusMessage.text == "Undid caption edit")
            #expect(workspace.usesWorkspaceHistory(.redo, in: preview))

            #expect(workspace.handleReviewHistoryShortcut(.redo, in: sheet))
            await workspace.reviewUndoTask?.value
            let verified = try await workspace.metadata.read(photo.sidecar)
            #expect(verified.metadata.caption == "A caption")
            #expect(workspace.reviewStatusMessage.text == "Redid caption edit")

            workspace.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
                snapshot: .init(values: XMPMetadata(caption: "New"), creators: []))
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.pasteEditorialMetadata(surface: .preview)
            try #require(workspace.editorialPastes[photo.id] != nil)
            editor.delegate = nil
            editor.string = "New"
            editor.insertText(" words", replacementRange: NSRange(location: 3, length: 0))
            editor.breakUndoCoalescing()
            try #require(editor.string == "New words")
            #expect(workspace.handleReviewHistoryShortcut(.undo, in: preview))
            #expect(editor.string == "New")
            #expect(workspace.reviewUndoTask == nil)
            #expect(workspace.handleReviewHistoryShortcut(.redo, in: preview))
            #expect(editor.string == "New words")
            workspace.discardEditorialPaste(for: photo)
            withExtendedLifetime(updates) {}
        }
    }

    @Test func commandBarUndoNamesAndKeepsTheApprovedStep() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, photos in
            tab.selection = [photos[0].id]
            try await #require(workspace.rate(2, surfaceMode: .grid)).value
            let first = workspace.paletteAction(.init(command: .undoReview, alias: nil), surfaceMode: .grid)
            let step = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(first.title == "Undo \(step.name)")
            try await #require(workspace.rate(4, surfaceMode: .grid)).value
            first.perform()
            #expect(workspace.reviewUndoTask == nil)
            #expect(try await workspace.metadata.read(photos[0].sidecar).metadata.rating == 4)
            workspace.paletteAction(.init(command: .undoReview, alias: nil), surfaceMode: .grid).perform()
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(photos[0].sidecar).metadata.rating == 2)
        }
    }

    @Test func anEarlierAutosaveCanFinishAfterUndoWithoutLosingRedo() async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .grid, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, captures in
            defer { gate.resume() }
            let (caption, tagged) = (captures[0], captures[2])
            tab.selection = []
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(caption, in: tab, surfaceMode: .grid) { $0.caption = "Earlier draft" }
            tab.selection = [tagged.id]
            workspace.setPickedForSelection(false, surfaceMode: .grid)
            let tagChange = try #require(workspace.reviewUndoHistory.next(.undo))
            try #require(await tagChange.result())

            gate.arm()
            workspace.runReviewHistory(.undo)
            try await waitUntil { gate.entered }
            #expect(workspace.reviewUndoHistory.next(.redo) == nil)

            gate.resume()
            await workspace.reviewUndoTask?.value
            await workspace.metadataSaves.write(for: caption.id)?.value
            #expect(workspace.reviewStatusMessage.text == "Undid tag change")
            #expect(workspace.marksStore.entry(for: tagged.id).isTagged)
            let published = try Data(contentsOf: caption.sidecar)
            #expect(workspace.reviewUndoHistory.next(.redo) === tagChange)
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(!workspace.marksStore.entry(for: tagged.id).isTagged)
            #expect(try Data(contentsOf: caption.sidecar) == published)
            #expect(workspace.reviewStatusMessage.text == "Redid tag change")
        }
    }

    @Test func editableSecondFolderCannotInvalidateTheReceiptOfAnInFlightRedo() async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .grid, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, captures in
            defer { gate.resume() }
            let photo = captures[0]
            let destination = tab.lease.url.deletingLastPathComponent().appending(path: "Second Folder")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let secondJPEG = destination.appending(path: "Second.JPG")
            let original = try testJPEG()
            try original.write(to: secondJPEG)
            workspace.addTab(FolderLease(destination))
            let second = try #require(workspace.activeTab)
            try #require(second !== tab)
            await second.scanTask?.value
            let other = try #require(second.captures.first)
            workspace.activate(tab)
            // Returning to the folder starts a scan.
            await tab.scanTask?.value

            try await editCaption("Replay this caption", for: photo, in: workspace)
            try #require(workspace.canWriteMetadata(for: photo, in: tab))
            workspace.saveMetadata(photo)
            let write = try #require(workspace.metadataSaves.write(for: photo.id))
            await write.value
            let saved = try Data(contentsOf: photo.sidecar)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            try #require(!FileManager.default.fileExists(atPath: photo.sidecar.path))

            gate.arm()
            workspace.runReviewHistory(.redo)
            try await waitUntil { gate.entered }
            #expect(workspace.reviewStatusMessage.text != "Redid caption edit")
            workspace.folderTabs.activate(second.id)
            second.focus = other.id
            second.selection = [other.id]
            workspace.setPickedForSelection(true, surfaceMode: .grid)
            let tagChange = try #require(workspace.reviewUndoHistory.next(.undo))

            gate.resume()
            await workspace.reviewUndoTask?.value
            try #require(await tagChange.result())
            #expect(workspace.activeTab === second)
            #expect(second.focus == other.id && second.selection == [other.id])
            #expect(try Data(contentsOf: photo.sidecar) == saved)
            #expect(workspace.reviewStatusMessage.text == "Redid caption edit")

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!workspace.marksStore.entry(for: other.id).isTagged)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(try Data(contentsOf: secondJPEG) == original)
            #expect(workspace.activeTab === second && second.focus == other.id)
            await workspace.jobLog.flush()
            let log = await workspace.jobLog.snapshot()
            #expect(!log.entries.contains { $0.severity == .error })
            #expect(workspace.reviewStatusMessage.text == "Undid caption edit")
        }
    }

    @Test(arguments: [false, true])
    func metadataReplayFailureLogsAndReversesOnlyVerifiedWrites(_ redo: Bool) async throws {
        let publications = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let writer = XMPStore(beforePublish: {
            let fails = publications.withLock { remaining in
                guard let count = remaining else { return false }
                remaining = count - 1
                return count == 1
            }
            if fails { throw CocoaError(.fileWriteOutOfSpace) }
        })
        try await withShortlist(mode: .grid, writeMode: .sidecar, metadataWriter: writer) { workspace, tab, captures in
            let (first, last) = (captures[0], captures[2])
            let other = captures[1]
            tab.selection = [other.id]
            workspace.setPickedForSelection(false)
            let unrelated = try #require(workspace.reviewUndoHistory.next(.undo))
            try #require(await unrelated.result())

            tab.selection = [first.id, last.id]
            let rate = try #require(workspace.rate(4, surfaceMode: .grid))
            await rate.value
            let savedFirst = try Data(contentsOf: first.sidecar)
            let savedLast = try Data(contentsOf: last.sidecar)
            if redo {
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
                let success = await workspace.jobLog.snapshot()
                let completion = try #require(success.entries.first { $0.step == ReviewHistoryDirection.undo.completed })
                let undoEntries = success.entries.filter { $0.jobID == completion.jobID }
                #expect(undoEntries.count == 2)
                #expect(completion.message.contains("2 of 2 file changes completed"))
            }

            let direction: ReviewHistoryDirection = redo ? .redo : .undo
            let verified = redo ? first : last
            let failed = redo ? last : first
            publications.withLock { $0 = 2 }
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            let inverse: ReviewHistoryDirection = redo ? .undo : .redo
            #expect(workspace.reviewUndoHistory.next(inverse)?.name == "Completed Changes")
            if redo { #expect(workspace.reviewUndoHistory.next(.redo) == nil) }
            else { #expect(workspace.reviewUndoHistory.next(.undo) === unrelated) }
            #expect(workspace.reviewStatusMessage.text == nil)
            let log = await workspace.jobLog.snapshot()
            let failure = try #require(log.entries.first { $0.step == "\(direction.name) failed" && $0.severity == .error })
            let entries = log.entries.filter { $0.jobID == failure.jobID }
            let detail = try #require(entries.first { $0.step == "Metadata was not written" })
            #expect(detail.affectedPath == failed.sidecar.path)
            #expect(detail.context?.verifiedPaths == [verified.sidecar.path])
            #expect(detail.context?.failure?.stage == .writeMetadata)
            #expect(entries.count == 3)
            #expect(failure.message.contains("1 of 2 metadata writes completed"))

            #expect(try Data(contentsOf: first.sidecar) == savedFirst)
            #expect(!FileManager.default.fileExists(atPath: last.sidecar.path))
            workspace.runReviewHistory(inverse)
            await workspace.reviewUndoTask?.value
            if redo {
                #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
                #expect(!FileManager.default.fileExists(atPath: last.sidecar.path))
            } else {
                #expect(try Data(contentsOf: first.sidecar) == savedFirst)
                #expect(try Data(contentsOf: last.sidecar) == savedLast)
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
            }
            #expect(workspace.reviewUndoHistory.next(.undo) === unrelated)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.marksStore.entry(for: other.id).localMark?.picked == true)
        }
    }

    @Test func unverifiedMetadataPublicationIsLoggedAndEndsTheAttempt() async throws {
        let competingWrite = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let externalSidecar = Data("Written by another app during Undo".utf8)
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            if let url = competingWrite.withLock({ $0 }) { try? externalSidecar.write(to: url, options: .atomic) }
        })
        try await withShortlist(mode: .grid, writeMode: .sidecar, metadataWriter: writer) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = [photo.id]
            let rating = try #require(workspace.rate(3, surfaceMode: .grid))
            await rating.value
            try #require(workspace.reviewUndoHistory.next(.undo) != nil)
            competingWrite.withLock { $0 = photo.sidecar }

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(workspace.reviewUndoHistory.next(.redo) == nil)
            #expect(try Data(contentsOf: photo.sidecar) == externalSidecar)
            let log = await workspace.jobLog.snapshot()
            #expect(log.entries.contains { $0.step == "Metadata state could not be confirmed" && $0.affectedPath == photo.sidecar.path })
            #expect(log.entries.contains { $0.step == "Undo failed" && $0.message.contains("0 of 1 metadata writes completed") })
        }
    }

    @Test(arguments: [false, true])
    func tagReversalPreservesAnExternalSidecarEdit(_ redo: Bool) async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = [photo.id]
            workspace.setPickedForSelection(false)
            let tagged = try #require(workspace.reviewUndoHistory.next(.undo))
            try #require(await tagged.result())
            if redo {
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
            }
            let store = XMPStore()
            let before = try await store.read(photo.sidecar)
            _ = try await store.apply(XMPPatch(headline: .set("External editor")), to: photo.sidecar,
                                      expected: before.version)
            let external = try Data(contentsOf: photo.sidecar)
            let direction: ReviewHistoryDirection = redo ? .redo : .undo
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value

            #expect(try Data(contentsOf: photo.sidecar) == external)
            #expect(workspace.reviewUndoHistory.next(direction) == nil)
            let log = await workspace.jobLog.snapshot()
            let failure = try #require(log.entries.first { $0.step == "\(direction.name) failed" })
            #expect(log.entries.contains { $0.jobID == failure.jobID && $0.affectedPath == photo.sidecar.path
                && $0.context?.failure?.stage == .writeMetadata && $0.context?.verifiedPaths == [] })
        }
    }

    @Test func undoRefusesToChangeASidecarForAReplacedImage() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, _, captures in
            let photo = captures[0]
            try await editCaption("Preserve this caption", for: photo, in: workspace)
            workspace.saveMetadata(photo)
            await workspace.metadataSaves.write(for: photo.id)?.value
            let sidecar = try Data(contentsOf: photo.sidecar)
            let replacement = try testJPEG(red: 0.9)
            try replacement.write(to: photo.primary.url, options: .atomic)
            try #require(workspace.reviewUndoHistory.next(.undo) != nil)

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(workspace.reviewUndoHistory.next(.redo) == nil)
            #expect(workspace.reviewStatusMessage.text == nil)
            #expect(workspace.jobStatuses(includingBriefMetadataJobs: true).contains { $0.phase == .failed })
            #expect(try Data(contentsOf: photo.sidecar) == sidecar)
            #expect(try Data(contentsOf: photo.primary.url) == replacement)
        }
    }

    @Test func aFailedUndoDoesNotLeaveThePriorConfirmationVisible() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { workspace, tab, captures in
            let (first, next) = (captures[0], captures[2])
            for photo in [first, next] {
                tab.focus = photo.id
                try await editCaption("Saved caption", for: photo, in: workspace)
                workspace.saveMetadata(photo)
                await workspace.metadataSaves.write(for: photo.id)?.value
            }
            let foreign = try testJPEG(red: 0.9)
            try foreign.write(to: first.primary.url, options: .atomic)
            let untouched = try Data(contentsOf: first.sidecar)

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            try #require(workspace.reviewStatusMessage.text == "Undid caption edit")

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == nil)
            #expect(try Data(contentsOf: first.primary.url) == foreign)
            #expect(try Data(contentsOf: first.sidecar) == untouched)
            await workspace.jobLog.flush()
            let entries = await workspace.jobLog.snapshot().entries
            #expect(entries.contains { $0.step == "Undo failed" && $0.severity == .error })

            workspace.postReviewStatus("Copied filename")
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(workspace.reviewStatusMessage.text == "Copied filename")
        }
    }

    @Test func undoKeepsQueuedRatingAndColorChangesSeparate() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let photo = captures[0]
            tab.selection = [photo.id]
            let rating = try #require(workspace.rate(4, surfaceMode: .grid))
            let color = try #require(workspace.setLabel(.blue, surfaceMode: .grid))
            await rating.value
            await color.value

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            let undoneLabel = try await workspace.metadata.readEmbedded(photo.primary.url)
            #expect(undoneLabel.rating == 4)
            #expect(undoneLabel.label == nil)
            #expect(workspace.reviewStatusMessage.text == "Undid color label change")

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(workspace.reviewStatusMessage.text == "Undid rating change")
        }
    }

    @Test func batchUndoReevaluatesTheFilterWithoutRevealingOnePhoto() async throws {
        try await withShortlist(mode: .grid) { workspace, tab, captures in
            let targets = Set([captures[0].id, captures[2].id])
            tab.selection = targets
            workspace.setPickedForSelection(false, surfaceMode: .grid)
            let action = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(await action.result())
            #expect(targets.isDisjoint(with: tab.visible.map(\.id)))
            let focus = tab.focus

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(targets.isSubset(of: Set(tab.visible.map(\.id))))
            #expect(tab.focus == focus)
            #expect(tab.contactSheetReveal == nil)

            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(targets.isDisjoint(with: tab.visible.map(\.id)))
        }
    }

    private func editCaption(_ caption: String, for capture: PhotoCapture, in workspace: Workspace) async throws {
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        try #require(workspace.drafts[capture.id] != nil)
        workspace.updateMetadata(capture) { $0.caption = caption }
        try #require(workspace.drafts[capture.id]?.isDirty == true)
    }

    private func createConflictingCaptionDraft(for capture: PhotoCapture, in workspace: Workspace) async throws -> XMPSnapshot {
        try await editCaption("First draft correction", for: capture, in: workspace)
        let writer = XMPStore()
        let missing = try await writer.read(capture.sidecar)
        try #require(!missing.version.exists)
        let external = try await writer.apply(
            XMPPatch(rating: .set(4), caption: .set("External caption"), credit: .set("External credit")),
            to: capture.sidecar, expected: missing.version
        )
        _ = try await saveAndWait(capture, in: workspace)
        try #require(workspace.metadataErrors[capture.id] == XMPStoreError.conflict.localizedDescription)
        workspace.activeTab?.focus = capture.id
        return external
    }

    private func saveAndWait(_ capture: PhotoCapture, in workspace: Workspace) async throws -> String? {
        var destination: String?
        workspace.saveMetadata(capture, advance: true) { destination = $0 }
        try #require(workspace.metadataPending.contains(capture.id))
        try await waitUntil { !workspace.metadataPending.contains(capture.id) }
        await workspace.focusedMetadataTask?.value
        return destination
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(predicate())
    }

    private func withShortlist(
        mode: ReviewMode, writeMode: MetadataWritePolicy = .default, paired: Bool = false,
        transferFault: @escaping FileOperations.FaultInjection = { _, _ in },
        metadataWriter: XMPStore = XMPStore(),
        embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility),
        _ body: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = testPrivateDirectory
            .appending(path: "frame-review-caption-advance-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let names = ["A.JPG", "B.JPG", "C.JPG", "D.JPG", "E.JPG"]
        let jpeg = try testJPEG()
        for name in names {
            let file = photos.appending(path: name)
            try jpeg.write(to: file)
            if paired { try Data([1]).write(to: file.deletingPathExtension().appendingPathExtension("ARW")) }
        }

        let workspace = testWorkspace(
            supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
            transferFault: transferFault, metadataWriter: metadataWriter, embeddingMetadataWriter: embeddingMetadataWriter
        )
        workspace.preferences.autoAdvance = false
        workspace.preferences.metadataWriteMode = writeMode
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        defer { for openTab in workspace.tabs { workspace.close(openTab) } }
        tab.mode = mode
        workspace.surveyHasFocus = mode != .grid
        tab.isLoading = false
        tab.scope = .picks
        var captures: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(tab.lease.url) where batch.isComplete { captures = batch.captures }
        try #require(captures.compactMap { $0.raster?.url.lastPathComponent } == names)
        try #require(captures.allSatisfy { $0.isPair == paired })
        let picks = captures.filter { $0.id != captures[3].id }
        workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: picks.map { ($0.id, LocalMark(picked: true)) }))
        tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings)
        tab.selection = [captures[0].id, captures[2].id, captures[3].id]
        tab.focus = captures[0].id
        try await body(workspace, tab, captures)
    }

    private func testJPEG(red: CGFloat = 0.3) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: red, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}

@MainActor
private final class CaptionHistoryObserver: NSObject, NSTextViewDelegate {
    let onChange: (String) -> Void

    init(onChange: @escaping (String) -> Void) {
        self.onChange = onChange
    }

    func textDidChange(_ notification: Notification) {
        if let editor = notification.object as? NSTextView { onChange(editor.string) }
    }
}


private final class HistoryPublishGate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (armed: false, entered: false))
    private let release = DispatchSemaphore(value: 0)

    var entered: Bool { state.withLock { $0.entered } }

    func arm() { state.withLock { $0.armed = true } }

    func pause() throws {
        let pause = state.withLock { state in
            guard state.armed else { return false }
            state.armed = false
            state.entered = true
            return true
        }
        if pause, release.wait(timeout: .now() + .seconds(10)) != .success {
            throw CocoaError(.userCancelled)
        }
    }

    func resume() { release.signal() }
}

extension CaptionAdvanceTests {
    @Test func undoKeepsSelectionMadeBeforeReplay() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { w, tab, captures in
            tab.choose(captures[0].id, extending: false, toggling: false)
            let task = try #require(w.rate(4, surfaceMode: .grid))
            await task.value
            try #require(w.reviewUndoHistory.next(.undo)?.settled == true)
            tab.choose(captures[1].id, extending: false, toggling: false)
            tab.choose(captures[2].id, extending: false, toggling: true)
            let selection = tab.selection
            let focus = tab.focus
            try #require(selection == [captures[1].id, captures[2].id])
            w.runReviewHistory(.undo)
            await w.reviewUndoTask?.value
            try #require(w.reviewUndoHistory.next(.redo) != nil)
            let restored = try await w.metadata.read(captures[0].sidecar)
            try #require(restored.metadata.rating != 4)
            #expect(tab.focus == focus)
            #expect(tab.selection == selection)
            await w.focusedMetadataTask?.value
        }
    }

    @Test(arguments: [true, false])
    func filteredRatingRespectsAdvanceAtSubmission(auto: Bool) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { w, tab, originals in
            w.preferences.autoAdvance = auto
            for cap in originals {
                let before = try await w.metadata.read(cap.sidecar)
                _ = try await w.metadata.apply(XMPPatch(rating: .set(5)), to: cap.sidecar, expected: before.version,
                                               sourceFiles: cap.files.filter { $0.kind.isImage })
                w.marksStore.setRating(5, for: cap.id)
            }
            let captures = try await scanTestCaptures(in: tab.lease.url)
            try #require(captures.map(\.id) == originals.map(\.id))
            tab.scope = .all
            tab.enabledRatings = Set(4...5)
            tab.replaceCaptures(captures, complete: true, marks: w.marksStore.localSnapshot, ratings: w.ratings)
            tab.choose(captures[1].id, extending: false, toggling: false)
            let task = try #require(w.rate(2, surfaceMode: .preview))
            let atSubmission = tab.focused?.filename
            let expected = auto ? "C.JPG" : "B.JPG"
            await task.value
            let saved = try await w.metadata.read(captures[1].sidecar)
            try #require(saved.metadata.rating == 2)
            #expect(atSubmission == expected)
            #expect(tab.focused?.filename == expected)
            if !auto {
                tab.advance(by: 1, surfaceMode: .preview)
                #expect(tab.focused?.filename == "C.JPG")
                #expect(tab.position[captures[1].id] == nil)
            }
            await w.focusedMetadataTask?.value
        }
    }
}


extension CaptionAdvanceTests {
    @Test func verifiedSaveBetweenDragStartAndDropUpdatesOnlyTheReviewedPhoto() async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar) { w, tab, photos in
            let root = tab.lease.url.deletingLastPathComponent()
            let dest = root.appending(path: "Deliver", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            _ = w.access.authorize(root)
            let first = photos[0]
            tab.selection = [first.id]
            try await editCaption("Final caption", for: first, in: w)
            w.saveMetadata(first, advance: false, surfaceMode: .grid)
            let drag = w.freezePhotoDrag([first], lease: tab.lease)
            w.acceptFileCommand(drag)
            let outbound = try await w.currentPhotosForPasteboard(drag)
            w.finishFileCommand(drag)
            #expect(ReviewPhotoDrag.outboundFiles(for: outbound).contains { $0.url == first.sidecar })
            try #require(w.receivePhotoDrop(drag, into: PhotoDropDestination(dest, workspace: w), move: false))
            await w.dropTransferTask?.value
            let target = dest.appending(path: first.sidecar.lastPathComponent)
            #expect(try await w.metadata.read(target).metadata.caption == "Final caption")
        }
    }

    @Test func inlineRenameKeepsTheEarlierCaptionWhenTheSourceTabCloses() async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .preview, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { workspace, tab, photos in
            defer { gate.resume() }
            let first = photos[0]
            let bytes = try Data(contentsOf: first.primary.url)
            tab.selection = [first.id]
            try await editCaption("Before rename", for: first, in: workspace)
            gate.arm()
            workspace.saveMetadata(first, surfaceMode: .preview)
            try await waitUntil { gate.entered }
            let rename = try #require(workspace.renamePhotoInline(first, stem: "Edited", in: tab))
            workspace.close(tab)
            gate.resume()
            await rename.value
            await workspace.transferTask?.value
            try #require(workspace.currentJob?.isComplete == true)
            #expect(try Data(contentsOf: first.directory.appending(path: "Edited.JPG")) == bytes)
            let sidecar = try await workspace.metadata.read(first.directory.appending(path: "Edited.JPG.xmp"))
            #expect(sidecar.metadata.caption == "Before rename")
            #expect(!FileManager.default.fileExists(atPath: first.primary.url.path))
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        }
    }

    enum CopySource: CaseIterable { case folder, closedFolder, photo }

    @Test(arguments: CopySource.allCases)
    func folderCopyWaitsForCaptionPublication(_ sourceKind: CopySource) async throws {
        let gate = HistoryPublishGate()
        try await withShortlist(mode: .preview, writeMode: .sidecar,
                                metadataWriter: XMPStore(beforePublish: gate.pause)) { w, tab, photos in
            defer { gate.resume() }
            let root = tab.lease.url.deletingLastPathComponent()
            let dest = root.appending(path: "Backup", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            _ = w.access.authorize(root)
            let first = photos[0]
            tab.selection = [first.id]
            try await editCaption("Final credit", for: first, in: w)
            gate.arm()
            w.saveMetadata(first, advance: false, surfaceMode: .preview)
            try await waitUntil { gate.entered }
            if sourceKind == .closedFolder { w.close(tab) }
            if sourceKind == .photo {
                try #require(w.receivePhotoDrop(PhotoFileSelection([first], lease: tab.lease),
                                                into: PhotoDropDestination(dest, workspace: w), move: false))
            } else {
                let drop = try #require(w.previewFolderDrop([tab.lease.url], into: dest, action: .copy))
                try #require(w.transferDroppedFolders(drop))
            }
            let task = w.dropTransferTask
            let deadline = ContinuousClock.now + .seconds(2)
            while w.dropTransferTask != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let finishedEarly = w.dropTransferTask == nil
            #expect(!finishedEarly)
            gate.resume()
            await task?.value
            await w.metadataSaves.write(for: first.id)?.value
            let source = try await w.metadata.read(first.sidecar).metadata.caption
            let output = sourceKind == .photo ? dest : dest.appending(path: "Photos")
            let target = output.appending(path: first.sidecar.lastPathComponent)
            let result = try await w.metadata.read(target).metadata.caption
            try #require(source == "Final credit")
            try #require(FileManager.default.fileExists(atPath: output.appending(path: "A.JPG").path))
            #expect(result == source)
            let published = try FileManager.default.contentsOfDirectory(atPath: output.path)
            #expect(!published.contains { $0.hasPrefix(".frame-review-xmp-") && $0.hasSuffix(".tmp") })
        }
    }
}


extension CaptionAdvanceTests {
    @Test(arguments: [false, true])
    func partialPhotoDropKeepsVerifiedUndo(move: Bool) async throws {
        try await withShortlist(mode: .grid, writeMode: .sidecar, transferFault: { item, stage in
            if item.group == 1, case .beforePublish = stage { throw CocoaError(.fileWriteUnknown) }
        }) { w, tab, photos in
            let root = tab.lease.url.deletingLastPathComponent()
            let dest = root.appending(path: "Partial", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            _ = w.access.authorize(root)
            try #require(w.receivePhotoDrop(PhotoFileSelection(Array(photos.prefix(2)), lease: tab.lease),
                                            into: PhotoDropDestination(dest, workspace: w), move: move))
            await w.dropTransferTask?.value
            let published = try FileManager.default.contentsOfDirectory(atPath: dest.path)
            try #require(published == ["A.JPG"])
            let source = try Data(contentsOf: tab.lease.url.appending(path: "A.JPG"))
            let copy = try Data(contentsOf: dest.appending(path: "A.JPG"))
            try #require(copy == source)
            try #require(FileManager.default.fileExists(atPath: tab.lease.url.appending(path: "B.JPG").path))
            let undo = w.reviewUndoHistory.next(.undo)
            try #require(undo?.settled == true)
            w.runReviewHistory(.undo)
            await w.reviewUndoTask?.value
            #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path).isEmpty)
            #expect(try Data(contentsOf: tab.lease.url.appending(path: "A.JPG")) == source)
            w.runReviewHistory(.redo)
            await w.reviewUndoTask?.value
            #expect(try Data(contentsOf: dest.appending(path: "A.JPG")) == source)
        }
    }
}

extension CaptionAdvanceTests {
    @Test(arguments: [false, true])
    func filterRemovalDoesNotReselectAtExport(auto: Bool) async throws {
        try await withShortlist(mode: .preview, writeMode: .sidecar) { w, tab, caps in
            w.preferences.autoAdvance = auto
            tab.scope = .all
            tab.enabledRatings = [0]
            for cap in caps { w.marksStore.setRating(0, for: cap.id) }
            tab.replaceCaptures(caps, complete: true, marks: w.marksStore.localSnapshot, ratings: w.ratings)
            tab.choose(caps[0].id, extending: false, toggling: false)
            tab.choose(caps[1].id, extending: false, toggling: true)
            try #require(tab.selectedCaptures(in: .grid).map(\.filename) == ["A.JPG", "B.JPG"])
            let task = try #require(w.rate(2, surfaceMode: .preview))
            await task.value
            try #require(try await w.metadata.read(caps[1].sidecar).metadata.rating == 2)
            if !auto { tab.advance(by: 1, surfaceMode: .preview) }
            try #require(tab.position[caps[1].id] == nil)
            let visible = tab.selectedCaptures(in: .grid).map(\.filename)
            w.clearReviewFilters(in: tab)
            w.beginExport(in: .grid)
            let draft = try #require(w.exports.draft)
            let batch = draft.captures.map(\.filename)
            #expect(visible == ["A.JPG"])
            #expect(batch == ["A.JPG"])
            await w.focusedMetadataTask?.value
        }
    }
}
