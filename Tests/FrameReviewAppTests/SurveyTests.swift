import AppKit
import FrameReviewCore
import Foundation
import Testing
import SwiftUI
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct SurveyTests {
    @Test(arguments: [ReviewMode.grid, .survey], [false, true])
    func detailsAndShortcutsEditTheSameSinglePhoto(mode: ReviewMode, selected: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let (a, c) = (photos[0], photos[2])
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        let target = selected ? a : c
        let selection: Set<String> = selected ? [a.id] : []
        tab.selection = selection
        tab.anchor = selected ? a.id : nil
        workspace.browsePhoto(c.id, in: tab, mode: mode)
        await workspace.focusedMetadataTask?.value

        let details = InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: mode)
        try #require(details.capture == target && details.availableDraft != nil)
        #expect(tab.focused(in: mode) == c)
        #expect(workspace.selectionMetadataScope(in: mode) == nil)
        #expect(workspace.exportAction(in: mode).isEnabled == selected)
        #expect(workspace.fileTargets(in: mode) == (selected ? [a] : []))
        #expect(workspace.markButtonAction(.rate4, for: c, in: mode).isEnabled == !selected)
        workspace.updateInspectorMetadata(target, in: tab, surfaceMode: mode) { $0.caption = "Typed" }
        if selected {
            workspace.updateInspectorMetadata(c, in: tab, surfaceMode: mode) { $0.caption = "Wrong" }
            #expect(!workspace.metadataSaveAction(in: mode, displayed: c).isEnabled)
        }
        try await workspace.flushMetadataAutosaves(for: [target])
        let current = try #require(tab.byID[target.id])
        try #require(workspace.markButtonAction(.rate4, for: current, in: mode).isEnabled)
        try #require(fixture.key("4", mode: mode))
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(target.sidecar).metadata.caption == "Typed")
        workspace.editorialClipboard = EditorialClipboard(sourceName: "Test.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Pasted"), creators: []))
        workspace.rememberMetadataPasteFields([.metadata(.caption)])
        let paste = workspace.paletteAction(.init(command: .pasteMetadata, alias: nil), surfaceMode: mode)
        try #require(paste.isEnabled)
        paste.perform()
        try #require(workspace.editorialPastes[target.id] != nil)
        if selected {
            workspace.browsePhoto(photos[3].id, in: tab, mode: mode)
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(tab.focused(in: mode) == photos[3])
        }
        let apply = workspace.metadataSaveAction(in: mode, displayed: tab.byID[target.id])
        try #require(apply.isEnabled)
        apply.perform()
        await workspace.metadataSaves.drainWrites()
        let values = try await workspace.metadata.read(target.sidecar).metadata
        #expect(values.caption == "Pasted" && values.rating == 4)
        #expect(tab.selection == selection)
        #expect(tab.anchor == (selected ? a.id : nil))
        for other in photos where other.id != target.id {
            #expect(!FileManager.default.fileExists(atPath: other.sidecar.path))
        }
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func saveAndNextMovesOnlyAnExplicitSingleSelection(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        let (a, b, c) = (photos[0], photos[1], photos[2])
        workspace.select(a.id, surfaceMode: mode)
        workspace.browsePhoto(c.id, in: tab, mode: mode)
        try #require(tab.selectedCaptures(in: mode) == [a])
        for (from, to, direction) in [(a, b, 1), (b, a, -1)] {
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(from, in: tab, surfaceMode: mode) { $0.caption = from.filename }
            let save = workspace.metadataSaveAction(in: mode, displayed: from) {
                workspace.saveMetadata(from, advance: true, surfaceMode: mode, direction: direction)
            }
            try #require(save.isEnabled)
            save.perform()
            #expect(tab.selection == [to.id] && tab.anchor == to.id)
            #expect(tab.focused(in: mode)?.id == to.id)
            await workspace.metadataSaves.drainWrites()
            #expect(try await workspace.metadata.read(from.sidecar).metadata.caption == from.filename)
        }
        workspace.clearSelection(surfaceMode: mode, keepingFocus: true)
        await workspace.focusedMetadataTask?.value
        workspace.saveMetadata(try #require(tab.byID[a.id]), advance: true, surfaceMode: mode)
        #expect(tab.selection.isEmpty && tab.focused(in: mode)?.id == b.id)
        #expect(!FileManager.default.fileExists(atPath: c.sidecar.path))
    }

    @Test func lightTableInspectionUsesOneEditorAndRetainsTheExportSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags(photos)
        let session = PreviewSession()
        workspace.previewSession = session
        workspace.showSurvey()
        let picked = Array(photos.prefix(2))
        let c = photos[2]
        tab.selection = Set(picked.map(\.id))
        tab.anchor = picked[0].id
        workspace.refreshSelectionMetadata(in: .survey)
        await workspace.selectionMetadataLoadTask?.value
        workspace.editSelectionMetadata(.metadata(.caption), value: .text("Group"))
        workspace.browsePhoto(c.id, in: tab, mode: .survey)
        try #require(workspace.selectionMetadataState.departure == nil)
        try #require(tab.survey.focused == c && workspace.selectionMetadataSession?.isDirty == true)
        workspace.inspectSurvey()
        let departure = try #require(workspace.selectionMetadataState.departure)
        workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
        try #require(tab.survey.isInspecting && session.magnification == .pixels)
        await workspace.focusedMetadataTask?.value
        #expect(workspace.selectionMetadataScope(in: .survey) == nil)
        #expect(workspace.selectionMetadataScope(in: .grid)?.captureIDs == tab.selection)
        #expect(workspace.fileTargets(in: .survey) == [c])
        #expect(workspace.fileTargets(in: .grid) == picked)
        #expect(workspace.exportAction(in: .survey).isEnabled)
        workspace.updateInspectorMetadata(c, in: tab, surfaceMode: .survey) { $0.caption = "Inspected" }
        try await workspace.flushMetadataAutosaves(for: [c])
        workspace.restoreSurvey()
        #expect(tab.selectedCaptures(in: .survey) == picked && tab.anchor == picked[0].id)
        #expect(workspace.selectionMetadataScope(in: .survey)?.captureIDs == tab.selection)
        #expect(try await workspace.metadata.read(c.sidecar).metadata.caption == "Inspected")
        #expect(picked.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test func auditNestedRAWRatingLeavesOtherJPEGUnchanged() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photo) = (fixture.workspace, fixture.tab, fixture.photos[1])
        let source = photo.primary.url
        let sidecar = source.appendingPathExtension("xmp")
        let raw = source.appendingPathExtension("NEF")
        _ = try await XMPStore().apply(.init(rating: .set(4), caption: .set("For JPEG only")), to: sidecar, expected: .missing)
        let before = try Data(contentsOf: sidecar)
        try Data([1]).write(to: raw)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        let other = try #require(tab.visible.first { $0.primary.url == raw })
        try #require(other.files.count == 1 && tab.visible.contains { $0.primary.url == source })
        workspace.select(other.id, surfaceMode: .grid)
        try #require(workspace.selection(in: .grid).map(\.filename) == [other.filename])
        await workspace.rate(1, surfaceMode: .grid)?.value
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(sidecar).metadata.rating == 4)
        #expect(try Data(contentsOf: sidecar) == before)
    }

    @Test(arguments: [false, true])
    func auditSheetMenuPreviewsClickedPhotoWhileTableOpen(tagged: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.presentReviewWindow = { _ in }
        fixture.seedTags([photos[0], photos[2]])
        workspace.showSurvey()
        workspace.chooseSurvey(photos[0].id)
        workspace.surveyHasFocus = false
        let clicked = photos[tagged ? 2 : 1]
        try #require(tab.mode == .survey && tab.focus == photos[0].id)
        try #require(tab.position[clicked.id] != nil && (tab.survey.position[clicked.id] != nil) == tagged)
        let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: clicked, window: .contactSheet)
        menu.perform(.showPreview)
        #expect(tab.mode == .preview)
        #expect(tab.previewFocused?.filename == clicked.filename)
        #expect(tab.selection == [photos[0].id])
    }

    private func pasteActions(_ fixture: Fixture, photo: PhotoCapture, mode: ReviewMode) throws -> [ReviewCommandAction] {
        let workspace = fixture.workspace
        let menu = PhotoContextActions(workspace: workspace, tab: fixture.tab, capture: photo,
                                       window: mode == .grid ? .contactSheet : .preview)
        let contextual = try #require(menu.entries.compactMap { entry -> ReviewCommandAction? in
            guard case .item(let item) = entry, item.action == .pasteMetadata else { return nil }
            return item.command
        }.first)
        let search = try #require(CommandSearch.results(for: "paste IPTC", among: [.pasteMetadata], bindings: [:]).first)
        return [contextual, workspace.reviewCommandAction(.pasteMetadata, surfaceMode: mode),
                workspace.paletteAction(search, surfaceMode: mode)]
    }

    @Test(arguments: [(ReviewMode.grid, 0), (.preview, 1), (.preview, 2), (.compare, 2), (.survey, 0), (.survey, 2)])
    func pasteIntoCurrentPhotoPreservesSheetSelection(mode: ReviewMode, selectedCount: Int) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photo) = (fixture.workspace, fixture.tab, fixture.photos[1])
        if mode == .survey {
            fixture.seedTags(fixture.photos)
            workspace.showSurvey()
            tab.survey.focus = photo.id
            tab.survey.isInspecting = selectedCount > 0
        } else {
            tab.mode = mode
            workspace.surveyHasFocus = mode != .grid
        }
        if mode == .compare { tab.reference = fixture.photos[0].id }
        let selection = Set(fixture.photos.prefix(selectedCount).map(\.id))
        tab.selection = selection
        tab.focus = photo.id
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "Caption"), creators: [])
        workspace.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg", snapshot: snapshot)
        workspace.rememberMetadataPasteFields([.metadata(.caption)])
        try #require(workspace.canPasteEditorialMetadata(in: mode))
        if selection.isEmpty { try #require(!workspace.exportAction(in: .grid).isEnabled) }
        let shortcut = ReviewKeyEvent(chord: .init(key: "v", modifiers: [.command, .shift]))
        let actions = try pasteActions(fixture, photo: photo, mode: mode)
        for action in actions {
            try #require(action.isEnabled)
            action.perform()
            try #require(workspace.editorialPastes[photo.id]?.origin == mode)
            #expect(workspace.editorialPastes.count == 1)
            #expect(tab.selection == selection)
            #expect(try pasteActions(fixture, photo: photo, mode: mode).allSatisfy { !$0.isEnabled })
            workspace.discardEditorialPaste(for: photo)
        }
        try #require(workspace.routeReviewKey(shortcut, surface: .metadata, mode: mode))
        try #require(workspace.editorialPastes[photo.id]?.origin == mode)
        workspace.discardEditorialPaste(for: photo)
        try #require(fixture.key("v", [.command, .shift], mode: mode))
        try #require(workspace.editorialPastes[photo.id]?.origin == mode)
        #expect(tab.selection == selection)
        if selection.isEmpty { #expect(!workspace.exportAction(in: .grid).isEnabled) }
        #expect(fixture.photos.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        let apply = workspace.metadataSaveAction(in: mode)
        try #require(apply.isEnabled)
        apply.perform()
        await workspace.metadataSaves.drainWrites()
        for frame in fixture.photos {
            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.caption == (frame == photo ? "Caption" : nil))
        }
        #expect(tab.selection == selection)
    }

    @Test(arguments: [ReviewMode.preview, .compare])
    func inspectionEditsOnlyTheDisplayedCaptionWithTwoPhotosSelected(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.mode = mode
        if mode == .compare { tab.reference = photos[0].id }
        let selection: Set<String> = [photos[0].id, photos[1].id]
        tab.selection = selection
        tab.anchor = photos[0].id
        for photo in [photos[1], photos[2]] {
            tab.inspect(photo.id, in: mode)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: mode) { $0.caption = photo.filename }
            let save = workspace.metadataSaveAction(in: mode, displayed: photo)
            try #require(save.isEnabled)
            save.perform()
            await workspace.metadataSaves.drainWrites()
            #expect(tab.selection == selection && tab.anchor == photos[0].id)
        }
        for photo in photos {
            let saved = try await workspace.metadata.read(photo.sidecar)
            #expect(saved.metadata.caption == (photo == photos[1] || photo == photos[2] ? photo.filename : nil))
        }
    }

    @Test(arguments: [false, true])
    func pasteCommandsProtectUnfinishedCaptionsAndRecheckOpenMenus(batch: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photo) = (fixture.workspace, fixture.tab, fixture.photos[1])
        tab.selection = batch ? [photo.id, fixture.photos[2].id] : []
        tab.focus = photo.id
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        if batch {
            workspace.refreshSelectionMetadata(in: .grid)
            await workspace.selectionMetadataLoadTask?.value
        }
        let caption = InspectorField.metadata(.caption)
        workspace.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
                                                         snapshot: .init(values: XMPMetadata(caption: "Copied"), creators: []))
        let stale = try pasteActions(fixture, photo: photo, mode: .grid)
        try #require(stale.allSatisfy { $0.isEnabled })
        workspace.transferWorkflow.fileJobs = [
            .init(trash: PhotoFileSelection([batch ? fixture.photos[2] : photo], lease: tab.lease),
                  status: JobStatus(id: UUID(), workflow: .application, phase: .preparing), task: Task {})
        ]
        #expect(try pasteActions(fixture, photo: photo, mode: .grid).allSatisfy { !$0.isEnabled })
        workspace.transferWorkflow.fileJobs = []
        if batch { workspace.editSelectionMetadata(caption, value: .text("Unfinished")) }
        else { workspace.updateMetadata(photo) { $0.caption = "Unfinished" } }
        let actions = try pasteActions(fixture, photo: photo, mode: .grid)
        #expect(actions.allSatisfy { !$0.isEnabled })
        #expect(Set(actions.compactMap(\.disabledReason)).count == 1)
        for action in stale { action.perform() }
        #expect(!fixture.key("v", [.command, .shift], mode: .grid))
        #expect(workspace.editorialPastes.isEmpty)
        #expect(workspace.selectionMetadataState.departure == nil)
        if batch {
            #expect(workspace.selectionMetadataSession?.value(for: caption) == .shared(.text("Unfinished")))
            workspace.discardSelectionMetadataEdits()
        } else {
            #expect(workspace.inspectorDraft(for: photo)?.value.caption == "Unfinished")
            workspace.updateMetadata(photo) { $0.caption = nil }
        }
        #expect(fixture.photos.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test func pasteMenuLoadsTheClickedPhotoWithoutSelectingItForExport() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.selection = []
        tab.focus = photos[0].id
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        workspace.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
                                                         snapshot: .init(values: XMPMetadata(caption: "Copied"), creators: []))
        let clicked = photos[3]
        let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: clicked, window: .contactSheet)
        menu.perform(.pasteMetadata)
        await workspace.focusedMetadataTask?.value
        let deadline = ContinuousClock.now + .seconds(2)
        while workspace.editorialPastes.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        #expect(tab.selection.isEmpty && !workspace.exportAction(in: .grid).isEnabled)
        #expect(tab.focus == clicked.id)
        #expect(workspace.editorialPastes.values.map(\.capture) == [clicked])
        workspace.discardEditorialPaste(for: clicked)

        // Repeat the completion with a clipboard that was superseded during the load.
        let original = try #require(workspace.editorialClipboard)
        workspace.editorialClipboard = EditorialClipboard(sourceName: "New.jpg", snapshot: original.snapshot)
        workspace.pasteAfterFocus(original, to: clicked, in: .grid, tab: tab)
        #expect(workspace.editorialPastes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: clicked.sidecar.path))
    }

    @Test(arguments: [false, true], [false, true])
    func pasteOnCompareReferenceFollowsOnlyTheRequestedTransition(browseAway: Bool, group: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let (reference, candidate) = (photos[3], photos[1])
        tab.mode = .compare
        workspace.surveyHasFocus = true
        tab.reference = reference.id
        workspace.select(candidate.id, surfaceMode: .compare)
        if group { tab.selection = [candidate.id, photos[0].id] }
        let original = tab.selection
        await workspace.focusedMetadataTask?.value
        workspace.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
                                                         snapshot: .init(values: XMPMetadata(caption: "Copied"), creators: []))
        workspace.rememberMetadataPasteFields([.metadata(.caption)])
        // The image and filmstrip both present this Preview action.
        let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: reference)
        menu.perform(.pasteMetadata)
        try #require(tab.mode == .preview && tab.focus == reference.id)
        if browseAway {
            workspace.browsePhoto(candidate.id, in: tab, mode: .preview)
            workspace.browsePhoto(reference.id, in: tab, mode: .preview)
        }
        await workspace.focusedMetadataTask?.value
        if browseAway {
            for _ in 0..<10 { await Task.yield() }
            #expect(workspace.editorialPastes.isEmpty)
        } else {
            let deadline = ContinuousClock.now + .seconds(2)
            while workspace.editorialPastes.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
            #expect(workspace.editorialPastes.values.map(\.capture) == [reference])
            #expect(workspace.editorialPastes[reference.id]?.origin == .preview)
            workspace.discardEditorialPaste(for: reference)

            let original = try #require(workspace.editorialClipboard)
            workspace.editorialClipboard = EditorialClipboard(sourceName: "New.jpg", snapshot: original.snapshot)
            workspace.pasteAfterFocus(original, to: reference, in: .preview, tab: tab)
            #expect(workspace.editorialPastes.isEmpty)
        }
        #expect(tab.selection == original)
    }

    @Test(arguments: [false, true])
    func tiffCaptionSurvivesSidecarRegroupingWithoutBlockingTheFolder(legacySidecar: Bool) async throws {
        let clock = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        let fixture = try await Fixture(firstAsTIFF: true, metadataClock: clock)
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let image = fixture.photos[0]
        let stem = image.primary.url.deletingPathExtension()
        let sidecar = legacySidecar ? stem.appendingPathExtension("xmp") : image.sidecar
        _ = try await XMPStore().apply(.init(caption: .set("Saved")), to: sidecar, expected: .missing)
        let bytes = try Data(contentsOf: sidecar)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        let original = try #require(tab.visible.first { $0.primary == image.primary })
        try #require(original.reviewSidecar == sidecar)
        workspace.select(original.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(original, in: tab, surfaceMode: .grid) { $0.caption = "Keep me" }
        try #require(workspace.hasScheduledMetadataAutosave(for: original))

        let raw = stem.appendingPathExtension("NEF")
        try Data([1]).write(to: raw)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        try #require(tab.canReviewPhotos && tab.scanError == nil)
        let tiff = try #require(tab.visible.first { $0.primary == original.primary })
        let arrival = try #require(tab.visible.first { $0.primary.url == raw })
        #expect(tab.focused == tiff)
        #expect(workspace.drafts[arrival.id]?.isDirty != true)
        #expect(workspace.drafts[tiff.id]?.value.caption == "Keep me")
        #expect(workspace.hasScheduledMetadataAutosave(for: tiff) == !legacySidecar)
        if legacySidecar {
            #expect(arrival.reviewSidecar == sidecar)
            #expect(!workspace.metadataSaveAction(in: .grid, displayed: tiff).isEnabled)
            workspace.saveMetadata(tiff, in: tab, surfaceMode: .grid)
            #expect(workspace.metadataErrors[tiff.id] == XMPStoreError.sourceChanged.localizedDescription)
            #expect(!FileManager.default.fileExists(atPath: tiff.sidecar.path))
        }
        await workspace.drainMetadataAutosaves()
        if !legacySidecar {
            #expect(try await workspace.metadata.read(sidecar).metadata.caption == "Keep me")
            #expect(!FileManager.default.fileExists(atPath: arrival.sidecar.path))
            return
        }

        let other = fixture.photos[1]
        workspace.select(other.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(other, in: tab, surfaceMode: .grid) { $0.caption = "Independent" }
        await workspace.drainMetadataAutosaves()
        #expect(try await workspace.metadata.read(other.sidecar).metadata.caption == "Independent")
        #expect(try Data(contentsOf: sidecar) == bytes)
        #expect(try Data(contentsOf: raw) == Data([1]))

        try FileManager.default.removeItem(at: raw)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        let restored = try #require(tab.byID[original.id])
        workspace.select(restored.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        #expect(workspace.inspectorDraft(for: restored)?.value.caption == "Keep me")
        #expect(try Data(contentsOf: sidecar) == bytes)
        let save = workspace.metadataSaveAction(in: .grid, displayed: restored)
        try #require(save.isEnabled)
        save.perform()
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(sidecar).metadata.caption == "Keep me")
    }

    @Test(arguments: [false, true], [false, true])
    func batchCaptionFollowsTheReviewedTIFFWhenARAWArrives(paste: Bool, outsideEdit: Bool) async throws {
        let fixture = try await Fixture(firstAsTIFF: true)
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let (original, other) = (photos[0], photos[1])
        tab.focus = original.id
        tab.selection = [original.id, other.id]
        workspace.refreshSelectionMetadata(in: .grid)
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        let baseline = try #require(session.copyBaseline(for: original))
        let caption = InspectorField.metadata(.caption)
        if paste {
            let clipboard = EditorialClipboard(sourceName: "Source.jpg",
                                               snapshot: .init(values: XMPMetadata(caption: "Draft"), creators: []))
            try #require(workspace.stageSelectionMetadataPaste(clipboard, in: session.scope))
            session.draft.setChecked(true, for: caption)
        } else {
            workspace.editSelectionMetadata(caption, value: .text("Draft"), in: session.scope)
        }
        try #require(session.canSave)
        if outsideEdit {
            _ = try await XMPStore().apply(.init(caption: .set("External")), to: original.sidecar, expected: .missing)
        }
        let raw = original.primary.url.deletingPathExtension().appendingPathExtension("NEF")
        try Data([1]).write(to: raw)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        workspace.refreshSelectionMetadata(in: .grid)
        let tiff = try #require(tab.visible.first { $0.primary == original.primary })
        let arrival = try #require(tab.visible.first { $0.primary.url == raw })
        try #require(tiff.id != original.id && arrival.id == original.id)
        #expect(workspace.selectionMetadataState.departure == nil)
        try #require(workspace.selectionMetadataSession === session)
        #expect(session.scope.captureIDs == [tiff.id, other.id])
        #expect(session.copyBaseline(for: original.followingGrouping(of: tiff)) == baseline)
        #expect(session.copyBaseline(for: arrival) == nil)
        workspace.saveSelectionMetadata(in: session.scope)
        try await #require(session.saveTask).value
        #expect(session.isDirty == outsideEdit)
        if outsideEdit {
            #expect(try await workspace.metadata.read(tiff.sidecar).metadata.caption == "External")
            #expect(!FileManager.default.fileExists(atPath: other.sidecar.path))
            workspace.discardSelectionMetadataEdits(in: session.scope)
        } else {
            for photo in [tiff, other] {
                #expect(try await workspace.metadata.read(photo.sidecar).metadata.caption == "Draft")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: arrival.sidecar.path))
    }

    @Test(arguments: ["tif", "NEF"])
    func auditArrivalPreservesExistingIndependentJPEG(extensionName: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photo) = (fixture.workspace, fixture.tab, fixture.photos[1])
        let source = photo.primary.url
        _ = try await XMPStore().apply(.init(caption: .set("Private to JPEG")), to: source.appendingPathExtension("xmp"), expected: .missing)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        let original = try #require(tab.visible.first { $0.primary.url == source })
        try #require(original.files.count == 2)
        workspace.select(original.id, surfaceMode: .grid)
        try #require(workspace.selection(in: .grid).map(\.filename) == [original.filename])
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(original, in: tab, surfaceMode: .grid) { $0.caption = "Edited while waiting" }
        workspace.beginExport(in: .grid)
        let draft = try #require(workspace.exports.draft)
        try #require(draft.captures.first?.id == original.id)
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: original.id)
        let arrival = source.deletingPathExtension().appendingPathExtension(extensionName)
        try Data([1]).write(to: arrival)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        try #require(tab.visible.count == 6 && tab.visible.contains { $0.primary.url == source })
        #expect(workspace.selection(in: .grid).map(\.filename) == [original.filename])
        #expect(tab.focused?.filename == original.filename)
        #expect(tab.visibleArrivals.compactMap { tab.byID[$0]?.filename } == [arrival.lastPathComponent])
        let updated = try #require(tab.visible.first { $0.primary.url == source })
        let sibling = try #require(tab.visible.first { $0.primary.url == arrival })
        #expect(draft.captures.first?.id == updated.id)
        #expect(draft.captures.first?.primary.url == source)
        #expect(workspace.marksStore.entry(for: updated.id).localMark?.picked == true)
        #expect(workspace.marksStore.entry(for: sibling.id).localMark?.picked != true)
        try await workspace.flushMetadataAutosaves(for: [updated])
        #expect(try await workspace.metadata.read(updated.sidecar).metadata.caption == "Edited while waiting")
        #expect(!FileManager.default.fileExists(atPath: sibling.sidecar.path))
        tab.reference = sibling.id
        try FileManager.default.removeItem(at: arrival)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.focused?.filename == original.filename)
        #expect(workspace.selection(in: .grid).map(\.filename) == [original.filename])
        #expect(tab.visibleArrivals.isEmpty)
        #expect(tab.reference == nil)
        #expect(draft.captures.first?.id == original.id)
        workspace.exports.draft = nil
        await workspace.focusedMetadataTask?.value
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try await workspace.metadata.read(original.sidecar).metadata.caption == "Private to JPEG")
        #expect(workspace.drafts[original.id]?.value.caption == "Private to JPEG")
        #expect(tab.focused?.filename == original.filename)
    }

    @Test(arguments: [false, true])
    func deselectOnSheetKeepsHiddenLightTablePick(native: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.presentReviewWindow = { _ in }
        fixture.seedTags([frames[0], frames[2]])
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.selectAll(surfaceMode: .grid)
        workspace.chooseSurvey(frames[2].id, modifiers: .command)
        try #require(tab.selectedCaptures(in: .grid) == [frames[0], frames[1]])
        try #require(tab.selectedCaptures(in: .survey) == [frames[0], frames[2]])
        if native {
            workspace.applySheetSelection([frames[1].id], in: tab)
            #expect(tab.selection == [frames[1].id, frames[2].id])
            workspace.applySheetSelection([], in: tab)
            #expect(tab.focus == frames[1].id)
        } else {
            let action = workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
        }
        #expect(tab.selectedIDs(in: .grid).isEmpty)
        #expect(tab.selectedIDs(in: .survey) == [frames[2].id])
    }

    @Test func filteringOutADeselectedAnchorStartsTheNextRangeAtTheCurrentPhoto() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.select(photos[3].id, surfaceMode: .grid)
        try #require(fixture.key("space", mode: .grid))
        try #require(tab.anchor == photos[3].id && tab.selection.isEmpty)
        workspace.browsePhoto(photos[0].id, in: tab, mode: .grid)
        workspace.setFilenameQuery("portrait", in: tab)
        #expect(tab.anchor == nil)
        workspace.setFilenameQuery("", in: tab)
        workspace.select(photos[1].id, modifiers: .shift, surfaceMode: .grid)
        #expect(tab.selection == [photos[0].id, photos[1].id])
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func commandClickTogglesTheCurrentPhotoLikeSpace(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        let a = photos[0].id, b = photos[1].id
        workspace.select(a, surfaceMode: mode)
        workspace.browsePhoto(b, in: tab, mode: mode)
        try #require(fixture.key("space", mode: mode))
        try #require(tab.selection == [a, b] && tab.anchor == a)
        let generation = tab.navigationGeneration

        for expected: Set<String> in [[a], [a, b]] {
            workspace.select(b, modifiers: .command, surfaceMode: mode)
            #expect(tab.selection == expected)
            #expect(tab.focused(in: mode) == photos[1])
            #expect(tab.anchor == a)
            #expect(tab.navigationGeneration == generation)
        }
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func deselectStartsTheNextRangeAtTheCurrentPhoto(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        workspace.select(photos[0].id, surfaceMode: mode)
        workspace.browsePhoto(photos[2].id, in: tab, mode: mode)
        let action = workspace.reviewCommandAction(.deselectPhotos, surfaceMode: mode)
        try #require(action.isEnabled)
        action.perform()
        #expect(tab.anchor == nil && tab.focused(in: mode) == photos[2])
        workspace.select(photos[3].id, modifiers: .shift, surfaceMode: mode)
        #expect(tab.selection == [photos[2].id, photos[3].id])
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func deselectAfterSpaceClearsTheAnchorEvenWhenNothingIsSelected(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        workspace.select(photos[0].id, surfaceMode: mode)
        try #require(fixture.key("space", mode: mode))
        try #require(tab.selection.isEmpty && tab.anchor == photos[0].id)
        workspace.browsePhoto(photos[2].id, in: tab, mode: mode)
        let clear = workspace.reviewCommandAction(.deselectPhotos, surfaceMode: mode)
        try #require(clear.isEnabled)
        clear.perform()
        #expect(!workspace.reviewCommandAction(.deselectPhotos, surfaceMode: mode).isEnabled)
        workspace.select(photos[3].id, modifiers: .shift, surfaceMode: mode)
        #expect(tab.selection == [photos[2].id, photos[3].id])
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func shiftArrowsAddSeparateGroupsForOneCaption(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        tab.inspect(photos[0].id, in: mode)
        try #require(fixture.key("rightArrow", .shift, mode: mode))
        try #require(fixture.key("rightArrow", mode: mode))
        try #require(fixture.key("rightArrow", mode: mode))
        #expect(tab.focused(in: mode) == photos[3])
        #expect(tab.selection == [photos[0].id, photos[1].id])

        try #require(fixture.key("rightArrow", .shift, mode: mode))
        let chosen = [photos[0], photos[1], photos[3], photos[4]]
        #expect(tab.editingTargets(in: mode) == chosen)
        #expect(tab.anchor == photos[3].id)
        try #require(fixture.key("leftArrow", .shift, mode: mode))
        #expect(tab.selection == [photos[0].id, photos[1].id, photos[3].id])
        try #require(fixture.key("rightArrow", .shift, mode: mode))

        workspace.refreshSelectionMetadata(in: mode)
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        try #require(session.scope.captureIDs == Set(chosen.map(\.id)))
        workspace.editSelectionMetadata(.metadata(.caption), value: .text("Team photo"), in: session.scope)
        workspace.saveSelectionMetadata(in: session.scope)
        try await #require(session.saveTask).value
        for photo in chosen {
            #expect(try await workspace.metadata.read(photo.sidecar).metadata.caption == "Team photo")
        }
        #expect(!FileManager.default.fileExists(atPath: photos[2].sidecar.path))
    }

    @Test func browsingEndsKeyboardExtensionButKeepsTheShiftClickAnchor() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.inspect(photos[4].id, in: .grid)
        try #require(fixture.key("leftArrow", .shift, mode: .grid))
        try #require(fixture.key("leftArrow", mode: .grid))
        try #require(fixture.key("rightArrow", mode: .grid))
        #expect(tab.anchor == photos[4].id)

        // Returning to D with plain arrows must not reopen the E–D range.
        try #require(fixture.key("rightArrow", .shift, mode: .grid))
        #expect(tab.selection == [photos[3].id, photos[4].id])
        #expect(tab.anchor == photos[3].id)
        for _ in 0..<4 { try #require(fixture.key("leftArrow", mode: .grid)) }
        workspace.select(photos[2].id, modifiers: .shift, surfaceMode: .grid)
        #expect(tab.selection == [photos[2].id, photos[3].id, photos[4].id])
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func lightTableRangesShrinkLikeSheetRangesAndKeepSeparatePicks(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            workspace.showSurvey()
        }
        workspace.select(photos[0].id, surfaceMode: mode)
        workspace.select(photos[2].id, modifiers: .command, surfaceMode: mode)
        workspace.select(photos[4].id, modifiers: .shift, surfaceMode: mode)
        #expect(tab.selection == [photos[0].id, photos[2].id, photos[3].id, photos[4].id])
        workspace.select(photos[3].id, modifiers: .shift, surfaceMode: mode)
        #expect(tab.selection == [photos[0].id, photos[2].id, photos[3].id])
        #expect(tab.anchor == photos[2].id)
    }

    @Test(arguments: [false, true])
    func finderClearAndClearFiltersRestoreTheSameProjection(finder: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.showsFilenameFind = true
        tab.scope = .selected
        tab.enabledRatings = [4]
        tab.enabledColors = [.blue]
        workspace.setFilenameQuery("portrait", in: tab)
        try #require(tab.position[photos[3].id] == nil)
        if finder {
            tab.pendingFinderPhotos = [photos[3].primary.url]
            workspace.finishFinderSelection(in: tab)
            #expect(tab.focus == photos[3].id && tab.selection == [photos[3].id])
            #expect(tab.contactSheetReveal?.captureID == photos[3].id)
        } else {
            workspace.reviewCommandAction(.clearFilters, surfaceMode: .grid).perform()
        }
        #expect(tab.filterSummary == nil && !tab.showsFilenameFind)
        #expect(tab.visible == photos)
    }

    @Test func comparisonKeepsAcceptedPairThroughDismissalAndMetadataDeparture() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.focus = photos[0].id
        tab.selection = Set(photos.prefix(3).map(\.id))
        workspace.refreshSelectionMetadata(in: .grid)
        await workspace.selectionMetadataLoadTask?.value
        workspace.editSelectionMetadata(.metadata(.caption), value: .text("Keep my place"))
        let compare = workspace.paletteAction(.init(command: .compareHorizontally, alias: nil), surfaceMode: .grid)
        try #require(compare.isEnabled)
        tab.focus = photos[1].id
        compare.perform()
        let departure = try #require(workspace.selectionMetadataState.departure)
        tab.reverse = true
        workspace.changeFilters()
        workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
        #expect(tab.mode == .compare)
        #expect(tab.reference == photos[0].id && tab.focus == photos[1].id)
        let pin = workspace.reviewCommandAction(.pinReference, surfaceMode: .compare)
        try #require(pin.isEnabled)
        tab.focus = photos[3].id
        pin.perform()
        #expect(tab.reference == photos[1].id && tab.focus == photos[2].id)
        workspace.reviewCommandAction(.compareVertically, surfaceMode: .compare).perform()
        #expect(tab.comparisonIsVertical && tab.reference == photos[1].id && tab.focus == photos[2].id)
    }

    @Test func contactSheetDetailsDepartureKeepsThePanelOnCancelAndClosesItOnDiscard() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.showsContactSheetDetails = true
        tab.selection = [photos[0].id, photos[1].id]
        workspace.refreshSelectionMetadata(in: .grid)
        await workspace.selectionMetadataLoadTask?.value
        workspace.editSelectionMetadata(.metadata(.caption), value: .text("In progress"))
        workspace.showsContactSheetDetails = false
        let cancel = try #require(workspace.selectionMetadataState.departure)
        #expect(workspace.preferences.showInspector)
        workspace.resolveSelectionMetadataDeparture(cancel, decision: .cancel)
        #expect(workspace.preferences.showInspector)
        workspace.showsContactSheetDetails = false
        let discard = try #require(workspace.selectionMetadataState.departure)
        workspace.resolveSelectionMetadataDeparture(discard, decision: .discard)
        #expect(!workspace.preferences.showInspector)
    }

    @Test func lightTableFeedbackFadesAndReturnsForANewMark() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let workspace = fixture.workspace
        let photo = fixture.photos[0]
        fixture.seedTags(fixture.photos)
        workspace.showSurvey()
        workspace.chooseSurvey(photo.id)
        let host = NSHostingView(rootView: SurveyMarkFeedback(workspace: workspace, captureID: photo.id))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 200, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func waitForFeedback(visible: Bool) async throws {
            let end = ContinuousClock.now + .seconds(4)
            while (host.fittingSize.width > 0) != visible && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
            }
            try #require((host.fittingSize.width > 0) == visible)
        }
        try await waitForFeedback(visible: true)
        try await waitForFeedback(visible: false)
        try await #require(workspace.rate(4, surfaceMode: .survey)).value
        try await waitForFeedback(visible: true)
        #expect(workspace.marksStore.entry(for: photo.id).rating == 4)
        await workspace.writeTask?.value
    }

    @Test func columnsSaveTheirOrientationAndArrowKeysFollowTheLayout() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let legacy = Data(#"{"autoAdvance":false,"thumbnailSize":202,"showInspector":false,"preferPairedJPEG":false}"#.utf8)
        #expect(try JSONDecoder().decode(ReviewPreferences.self, from: legacy).lightTableOrientation == .rows)

        fixture.seedTags(photos)
        workspace.showSurvey()
        workspace.chooseSurvey(photos[0].id)
        let groups = [photos.prefix(3).map(\.id), photos.suffix(2).map(\.id)]
        try #require(workspace.moveSurveyPhotos(into: groups, in: tab))
        workspace.setLightTableOrientation(.columns)

        let restored = testWorkspace(supportDirectory: fixture.root.appending(path: "Reopened"),
                                     defaults: workspace.defaults)
        #expect(restored.preferences.lightTableOrientation == .columns)
        #expect(tab.survey.rowCounts == [3, 2])
        #expect(tab.survey.frames == photos)
        #expect(tab.selection == [photos[0].id])

        tab.survey.tiles = SurveyLayout.frames(aspects: [0.7, 1, 1.3, 1.25, 0.8],
                                              in: CGSize(width: 1200, height: 800), rowCounts: [3, 2], orientation: .columns)
        #expect(fixture.key("rightArrow", mode: .survey))
        #expect(tab.survey.focus == photos[3].id)
        #expect(fixture.key("downArrow", mode: .survey))
        #expect(tab.survey.focus == photos[4].id)
        #expect(fixture.key("leftArrow", mode: .survey))
        #expect(tab.survey.focus == photos[2].id)
        #expect(fixture.key("upArrow", mode: .survey))
        #expect(tab.survey.focus == photos[1].id)
    }

    @Test func photoMenuSharesAvailabilityAndRechecksTheWholeGroupAtSubmission() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let photos = Array(fixture.photos.prefix(4))
        tab.selection = Set(photos.map(\.id))
        for photo in photos { workspace.marksStore.setRating(4, for: photo.id) }
        let actions = PhotoContextActions(workspace: workspace, tab: tab, capture: photos[0], window: .contactSheet)
        func marks() -> [PhotoContextActions.Item] {
            actions.entries.flatMap { entry -> [PhotoContextActions.Item] in
                switch entry {
                case .item(let item) where item.action == .toggleTag: [item]
                case .submenu(_, let items): items
                default: []
                }
            }
        }

        let available = marks()
        #expect(available.count == 1 + ShortcutCommand.ratingCommands.count + ShortcutCommand.colorCommands.count)
        #expect(available.allSatisfy { $0.enabled })
        #expect(available.first { $0.action == .rate4 }?.checked == true)
        workspace.marksStore.setRating(3, for: photos[3].id)
        #expect(!marks().contains { $0.action.rating != nil && $0.checked == true })
        let saved = try #require(available.first { $0.action == .colorBlue })
        workspace.transferWorkflow.fileJobs = [
            .init(trash: PhotoFileSelection([photos[3]], lease: tab.lease),
                  status: JobStatus(id: UUID(), workflow: .application, phase: .preparing), task: Task {})
        ]
        defer { workspace.transferWorkflow.fileJobs = [] }
        let blocked = marks()
        #expect(blocked.allSatisfy { !$0.enabled })
        #expect(Set(blocked.compactMap(\.command.disabledReason)).count == 1)
        actions.perform(saved)
        #expect(workspace.marksStore.pendingIDs.isEmpty)
        #expect(photos.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test func photoContextMenuOpensTheTaggedSetWithoutChangingSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        let tagged = [frames[0], frames[3]]
        fixture.seedTags(tagged)
        workspace.select(frames[0].id, modifiers: [], surfaceMode: .grid)
        workspace.select(frames[1].id, modifiers: .command, surfaceMode: .grid)
        let selection = Set([frames[0].id, frames[1].id])
        #expect(tab.selection == selection)
        workspace.setFilenameQuery("portrait", in: tab)
        #expect(!tab.visible.contains(frames[3]))

        // Right-click the untagged photo in the selection.
        let actions = PhotoContextActions(workspace: workspace, tab: tab, capture: frames[1], window: .contactSheet)
        _ = NSApplication.shared
        let menu = NSHostingMenu(rootView: PhotoContextMenu(actions: actions))
        #expect(menu.items.prefix(8).map(\.title) == [
            "Preview", "Light Table", "Export 2 Selected Photos…", "Open in macOS Preview", "Reveal in Finder", "", "Rename 2 Photos…", "Copy Metadata from This Photo",
        ])
        #expect(menu.items.last?.title == "Move 2 Photos to Trash")
        let trash = try #require(menu.item(withTitle: "Move 2 Photos to Trash"))
        #expect(trash.image != nil && trash.preferredImageVisibility == .visible)
        let lightTable = try #require(menu.item(withTitle: "Light Table"))
        #expect(lightTable.isEnabled)
        menu.performActionForItem(at: menu.index(of: lightTable))

        #expect(tab.mode == .survey)
        #expect(tab.survey.frames == tagged)
        #expect(tab.selection == selection)
    }

    @Test func filteringTheSheetShrinksBothSelectionsAndOnlyRatesTheRemainingPhotos() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let frames = fixture.photos
        fixture.seedTags(Array(frames.prefix(4)))
        #expect(fixture.key("n", mode: .grid))
        #expect(tab.mode == .survey)
        workspace.chooseSurvey(frames[0].id)
        workspace.chooseSurvey(frames[1].id, modifiers: .command)
        workspace.chooseSurvey(frames[2].id, modifiers: .command)
        #expect(tab.selection == Set(frames.prefix(3).map(\.id)))
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.surveyHasFocus = false
        let portraits = Array(frames.prefix(2))
        let ids = Set(portraits.map(\.id))
        #expect(tab.visible == portraits)
        #expect(tab.selection == ids)
        #expect(tab.survey.frames.count == 4)
        #expect(workspace.selectionMetadataScope?.captureIDs == ids)
        #expect(workspace.currentSelection == portraits)
        #expect(tab.selectedCaptures(in: .survey) == portraits)
        #expect(fixture.key("5", mode: .grid))
        #expect(ids.allSatisfy { workspace.metadataSaves.hasAdmission(for: $0) })
        await workspace.metadataSaves.drainWrites()
        for (i, photo) in frames.enumerated() {
            let snapshot = try await workspace.metadata.read(photo.sidecar)
            #expect((snapshot.metadata.rating ?? 0) == (i < 2 ? 5 : 0))
        }
        workspace.clearReviewFilters(in: tab)
        #expect(tab.selection == ids)
        workspace.chooseSurvey(frames[1].id, modifiers: .command)
        #expect(workspace.currentSelectionIDs == [frames[0].id])
        #expect(tab.survey.frames.count == 4)
        workspace.select(frames[0].id, modifiers: .command, surfaceMode: .grid)
        #expect(tab.selectedCaptures(in: .survey).isEmpty)
        #expect(tab.selection.isEmpty)
        #expect(workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isEnabled)
        #expect(tab.editingTargets(in: .grid).map(\.id) == [frames[0].id])
        let target = try #require(tab.survey.focused)
        await workspace.rate(1, surfaceMode: .survey)?.value
        #expect(try await workspace.metadata.read(target.sidecar).metadata.rating == 1)
        #expect(tab.selection.isEmpty)
        #expect(tab.survey.frames.count == 4)
    }

    @Test func metadataWarningFollowsEachWindowsInspectorRegardlessOfKeyWindow() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.presentReviewWindow = { _ in }
        fixture.seedTags([frames[0], frames[2]])
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.select(frames[0].id, surfaceMode: .grid)
        workspace.showSurvey()
        workspace.chooseSurvey(frames[2].id)
        workspace.marksStore.setError("Contact sheet issue", for: frames[0].id)
        workspace.marksStore.setError("Light table issue", for: frames[2].id)

        for (window, mode, frame) in [(ReviewWindow.contactSheet, ReviewMode.grid, frames[0]), (.preview, .survey, frames[2])] {
            workspace.surveyHasFocus = window == .contactSheet
            let inspector = InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: mode)
            let warning = try #require(workspace.reviewWarning(in: window)?.text)
            #expect(inspector.capture == frame)
            #expect(warning == (window == .contactSheet ? "Contact sheet issue" : "Light table issue"))
            #expect(workspace.focusedMetadataActivity(in: window) == nil)
        }
    }

    @Test func lightTableInspectorAndEmbedUseTheOriginatingView() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.presentReviewWindow = { _ in }
        fixture.seedTags([frames[0], frames[2]])
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.select(frames[0].id, surfaceMode: .grid)
        workspace.showSurvey()
        workspace.chooseSurvey(frames[2].id)
        #expect(tab.focused == frames[0])
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).capture == frames[2])
        workspace.selectAll(surfaceMode: .grid)
        workspace.chooseSurvey(frames[2].id, modifiers: .command)
        for mode in [ReviewMode.grid, .survey] {
            workspace.surveyHasFocus = mode == .grid
            let action = workspace.reviewCommandAction(.embedJPEG, surfaceMode: mode)
            try #require(action.isEnabled)
            action.perform()
            #expect(workspace.metadataPending == tab.selectedIDs(in: mode))
            await workspace.metadataSaves.drainWrites()
        }
    }

    @Test func sheetFilterProtectsOnlyChangesToTheEditedLightTableGroup() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.presentReviewWindow = { _ in }
        fixture.seedTags([frames[0], frames[2]])
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.showSurvey()
        workspace.selectAll(surfaceMode: .grid)
        workspace.chooseSurvey(frames[2].id, modifiers: .command)
        workspace.surveyHasFocus = true
        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        workspace.editSelectionMetadata(.metadata(.headline), value: .text("Unsaved"), in: session.scope)
        try #require(session.isDirty)
        workspace.surveyHasFocus = false
        workspace.setFilenameQuery("A-portrait", in: tab)
        try #require(workspace.selectionMetadataState.departure == nil)
        #expect(tab.selectedCaptures(in: .survey) == [frames[0], frames[2]])
        #expect(tab.selectedCaptures(in: .grid) == [frames[0]])
        workspace.setFilenameQuery("B-portrait", in: tab)
        let departure = try #require(workspace.selectionMetadataState.departure)
        #expect(workspace.departureApplyAction(departure).isEnabled)
        workspace.resolveSelectionMetadataDeparture(departure, decision: .cancel)
        #expect(tab.filenameQuery == "A-portrait")
        #expect(session.isDirty)

        let save = workspace.reviewCommandAction(.saveMetadata, surfaceMode: .survey)
        try #require(save.isEnabled)
        save.perform()
        try await #require(session.saveTask).value
        for (index, frame) in frames.enumerated() {
            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.headline == ([0, 2].contains(index) ? "Unsaved" : nil))
        }
    }

    @Test func commandPresentationAndExecutionRespectStaleTargetsAndDisabledReasons() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.clearSelection(surfaceMode: .grid)
        let unavailable = workspace.reviewCommandAction(.rate5, surfaceMode: .grid)
        #expect(!unavailable.isEnabled)
        #expect(unavailable.disabledReason != nil)
        workspace.select(frames[0].id, surfaceMode: .grid)
        #expect(ReviewCommandContext(.showLog, tab: tab, mode: .grid) == nil)
        #expect(ReviewCommandContext(.rate5, tab: tab, mode: .grid) == nil)
        #expect(ReviewCommandContext(.embedJPEG, tab: tab, mode: .grid) == nil)
        let paste = try #require(ReviewCommandContext(.pasteMetadata, tab: tab, mode: .grid))
        tab.inspect(frames[2].id, in: .grid)
        #expect(paste.matches(tab, mode: .grid))
        let frozen = try #require(ReviewCommandContext(.batchTemplate, tab: tab, mode: .grid))
        #expect(frozen.matches(tab, mode: .grid))
        #expect(!frozen.matches(tab, mode: .preview))
        let embed = workspace.reviewCommandAction(.embedJPEG, surfaceMode: .grid)
        tab.selection = [frames[1].id]
        #expect(!frozen.matches(tab, mode: .grid))
        #expect(!paste.matches(tab, mode: .grid))
        embed.perform()
        #expect(workspace.metadataPending == [frames[0].id])
        await workspace.metadataSaves.drainWrites()
        let rows = workspace.reviewCommandAction(.lightTableRows, surfaceMode: .grid)
        rows.perform()
        #expect(workspace.reviewCommandAction(.lightTableRows, surfaceMode: .grid).presentation.isChecked)
        #expect(!workspace.reviewCommandAction(.lightTableColumns, surfaceMode: .grid).presentation.isChecked)
    }

    @Test func commandsUseTheSelectionInTheirOwnWindow() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        let sheet = [frames[0], frames[1]]
        let table = [frames[0], frames[2]]
        fixture.seedTags(table)
        workspace.clearSelection(surfaceMode: .grid)
        // The real window presenter raises the sheet for Rename without closing Light Table.
        var presented: [ReviewWindow] = []
        workspace.presentReviewWindow = { presented.append($0) }
        workspace.showSurvey()
        #expect(tab.survey.focused == frames[0])
        #expect(tab.selection.isEmpty)
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.select(frames[1].id, surfaceMode: .grid)
        #expect(workspace.reviewCommandAction(.toggleTag, surfaceMode: .survey).isEnabled)
        #expect(tab.editingTargets(in: .survey) == [frames[0]])
        #expect(workspace.fileTargets(in: .survey).isEmpty)
        #expect(!workspace.reviewCommandAction(.exportPhotos, surfaceMode: .survey).isEnabled)
        workspace.selectAll(surfaceMode: .grid)
        workspace.chooseSurvey(frames[2].id, modifiers: .command)
        #expect(tab.selection == Set(frames.prefix(3).map(\.id)))
        for (mode, expected) in [(ReviewMode.grid, sheet), (.survey, table)] {
            workspace.surveyHasFocus = mode == .survey
            let window: ReviewWindow = mode == .grid ? .contactSheet : .preview
            let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: frames[0], window: window)
            #expect(menu.captures == expected)
            #expect(workspace.fileTargets(in: mode) == expected)
            #expect(workspace.capturesForDragging(frames[0], in: mode) == expected)
            #expect(workspace.selectionMetadataScope?.captureIDs == Set(expected.map(\.id)))
            // Both toolbars are live even when the other window has keyboard focus.
            workspace.surveyHasFocus.toggle()
            #expect(workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode).title == "Export 2 Selected Photos…")
            workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode).perform()
            #expect(workspace.exports.draft?.captures == expected)
            workspace.exports.draft = nil
            workspace.reviewCommandAction(.copyPhotos, surfaceMode: mode).perform()
            #expect(workspace.copyDraft?.copyCaptures == expected)
            workspace.transferWorkflow.draft = nil
            workspace.presentPrintLayout = {}
            workspace.reviewCommandAction(.printPhotos, surfaceMode: mode).perform()
            #expect(workspace.printLayout.selection?.photos.map(\.file) == expected.map(\.primary))
            workspace.printLayout.close()
            workspace.reviewCommandAction(.rename, surfaceMode: mode).perform()
            #expect(workspace.renameDraft?.renameCaptures == expected)
            workspace.transferWorkflow.draft = nil
        }
        #expect(presented.first == .preview)
        #expect(presented.last == .contactSheet)
        #expect(tab.mode == .survey)
        workspace.closePreview()
        #expect(tab.mode == .grid)
        #expect(tab.selection == Set(sheet.map(\.id)))
        workspace.clearReviewFilters(in: tab)
        #expect(workspace.currentSelection == sheet)
    }

    @Test(arguments: [false, true])
    func lightTableMarksTheVisibleGroupOrJustTheInspectedPhoto(inspecting: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, frames) = (fixture.workspace, fixture.tab, fixture.photos)
        let (a, b, c) = (frames[0], frames[1], frames[2])
        fixture.seedTags([a, c])
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.selectAll(surfaceMode: .grid)
        workspace.chooseSurvey(c.id, modifiers: .command)
        tab.survey.isInspecting = inspecting
        let sheet = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        workspace.windowRouter.register(sheet, as: .contactSheet)
        let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: c)
        defer { preview.contentView = nil }
        try #require(tab.editingTargets(in: .grid) == [a, b])
        try #require(tab.selectedCaptures(in: .survey) == [a, c])
        let expected = inspecting ? [c] : [a, c]
        #expect(tab.editingTargets(in: .survey) == expected)
        #expect(fixture.key("4", mode: .survey))
        await workspace.metadataSaves.drainWrites()
        workspace.reviewCommandAction(.colorRed, surfaceMode: .survey).perform()
        await workspace.metadataSaves.drainWrites()
        for frame in frames {
            if expected.contains(frame) {
                let saved = try await workspace.metadata.read(frame.sidecar)
                #expect(saved.metadata.rating == 4)
                #expect(saved.metadata.label == LocalLabel.red.title)
            } else {
                #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))
            }
        }
        #expect(tab.selection == [a.id, b.id, c.id])
        #expect(fixture.key("t", mode: .survey))
        await workspace.metadataSaves.drainWrites()
        #expect(tab.survey.frames.map(\.id) == (inspecting ? [a.id] : []))
        #expect(tab.selection == (inspecting ? [a.id, b.id] : [b.id]))
        await workspace.writeTask?.value
    }

    @Test func untagFolderCountsAFilteredOutTagAlongsideNeverTaggedPhotos() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        workspace.showSurvey()
        await tab.allRatingsTask?.value
        let tagged = try #require(fixture.photos.last)
        workspace.setPicked(true, for: [tagged], in: tab, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        workspace.setFilenameQuery("portrait", in: tab)
        #expect(tab.position[tagged.id] == nil)
        #expect(tab.survey.frames.map(\.id) == [tagged.id])
        #expect(workspace.reviewCommandAction(.untagAll, surfaceMode: .grid).title == "Untag Entire Folder (1)")
        #expect(workspace.reviewCommandAction(.untagAll, surfaceMode: .survey).title == "Untag Entire Folder (1)")
        workspace.select(fixture.photos[0].id, surfaceMode: .grid)
        try await #require(workspace.rate(3, surfaceMode: .grid)).value
        #expect(workspace.knownTagCount(in: tab) == 1)
    }

    @Test func emptySurveyFollowsTagsAndUntagAllIsOneUndoableFolderEdit() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let frames = fixture.photos
        workspace.showSurvey()
        #expect(tab.survey.frames.isEmpty)
        let outside = "unrelated-folder"
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: outside)
        workspace.marksStore.setLocalMark(LocalMark(label: .blue), for: frames[3].id)
        workspace.selectAll(surfaceMode: .grid)
        workspace.toggleReviewTag(surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        #expect(tab.survey.frames.map(\.id) == frames.map(\.id))
        workspace.chooseSurvey(frames[0].id)
        workspace.chooseSurvey(frames[2].id, modifiers: .shift)
        #expect(tab.selection.count == 3)
        workspace.setFilenameQuery("portrait", in: tab)
        let selection = tab.selection
        #expect(tab.visible.count == 2)
        #expect(ShortcutCommand.untagAll.title == "Untag Entire Folder")
        let untagAllAction = workspace.reviewCommandAction(.untagAll, surfaceMode: .grid)
        #expect(untagAllAction.title == "Untag Entire Folder (\(frames.count))")
        let bindings = ShortcutPreset.builtIns[0].bindings
        #expect(CommandSearch.results(for: "untag all", among: ShortcutCommand.allCases, bindings: bindings).first?.command == .untagAll)
        #expect(CommandSearch.results(for: "untag this photo", among: ShortcutCommand.allCases, bindings: bindings).contains { $0.command == .removeFromSurvey })
        untagAllAction.perform()
        await workspace.metadataSaves.drainWrites()
        #expect(tab.survey.frames.isEmpty)
        #expect(tab.selection == selection)
        #expect(workspace.marksStore.entry(for: frames[3].id).localMark?.label == .blue)
        #expect(workspace.marksStore.entry(for: outside).localMark?.picked == true)
        await workspace.writeTask?.value
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.frames.map(\.id) == frames.map(\.id))
        #expect(tab.selection == selection)
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.frames.isEmpty)
        for frame in frames {
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.iptc[.photoMechanicTag] == .text("False"))
        }
    }

    @Test func removingTheLastSelectionMovesOnlyTheLightTableFocus() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let frames = fixture.photos
        let session = PreviewSession()
        workspace.previewSession = session
        fixture.seedTags([frames[0], frames[2], frames[3], frames[4]])
        workspace.showSurvey()
        workspace.chooseSurvey(frames[0].id)
        tab.survey.tiles = SurveyLayout.frames(aspects: [1, 1, 1, 1], in: CGSize(width: 900, height: 900))
        #expect(fixture.key("downArrow", mode: .survey))
        #expect(tab.survey.focus == frames[3].id)
        workspace.inspectSurvey(at: CGPoint(x: 0.3, y: 0.6))
        #expect(session.magnification == .pixels)
        #expect(fixture.key("rightArrow", mode: .survey))
        #expect(tab.survey.focus == frames[4].id)
        #expect(tab.selection == [frames[0].id])
        #expect(tab.anchor == frames[0].id)
        workspace.refreshSurvey(in: tab)
        #expect(tab.survey.focus == frames[4].id)
        #expect(session.candidate.anchor.image == CGPoint(x: 0.3, y: 0.6))
        #expect(fixture.key("escape", mode: .survey))
        #expect(tab.mode == .survey && !tab.survey.isInspecting)
        #expect(session.magnification == .fit)
        workspace.chooseSurvey(frames[4].id)
        let window = try makePresentedPreviewWindow(workspace, tab: tab, capture: frames[4])
        defer { window.contentView = nil }
        #expect(fixture.key("/", mode: .survey))
        #expect(tab.survey.focus == frames[3].id)
        #expect(tab.selection.isEmpty)
        #expect(!workspace.reviewCommandAction(.removeFromSurvey, surfaceMode: .survey).isEnabled)
        workspace.chooseSurvey(frames[0].id)
        workspace.removeSurveyAction(frames[0]).perform()
        #expect(tab.survey.focus == frames[2].id)
        #expect(tab.selection.isEmpty)
        #expect(fixture.key("a", .command, mode: .survey))
        #expect(tab.selection == [frames[2].id, frames[3].id])
        workspace.select(frames[2].id, surfaceMode: .grid)
        #expect(fixture.key("/", mode: .grid))
        #expect(tab.survey.frames == [frames[3]])
        // Removing a tag on the Contact Sheet leaves the sheet selection in place.
        #expect(tab.selection == [frames[2].id])
        #expect(tab.selectedIDs(in: .survey).isEmpty)
        workspace.chooseSurvey(frames[3].id)
        #expect(fixture.key("d", .command, mode: .survey))
        #expect(tab.selection.isEmpty)
        #expect(tab.survey.frames.count == 1)
    }

    @Test func rowOnlyChangesUndoAndResetWithoutTouchingSortOrSavedSequence() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let f = fixture.photos, ids = f.map(\.id)
        workspace.setPicked(true, for: f, in: tab, surfaceMode: .grid)
        let tags = try #require(workspace.reviewUndoHistory.next(.undo))
        try #require(await tags.result())
        tab.sort = .filename
        workspace.showSurvey()
        #expect(tab.survey.rowCounts == nil)
        let rows = [Array(ids.prefix(4)), [ids[4]]]
        try #require(workspace.moveSurveyPhotos(into: rows, in: tab))
        #expect(tab.survey.rowCounts == [4, 1])
        #expect(!workspace.moveSurveyPhotos(into: rows, in: tab))
        #expect(tab.sort == .filename)
        #expect(tab.arrangement == nil)
        workspace.setFilenameQuery("portrait", in: tab)
        workspace.showSurvey()
        #expect(tab.survey.rowCounts == [4, 1])
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.rowCounts == nil)
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.rowCounts == [4, 1])
        workspace.resetSurveyRows()
        #expect(tab.survey.rowCounts == nil)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.rowCounts == [4, 1])
        let tagged = try #require(tab.byID[f[1].id])
        workspace.setPicked(false, for: [tagged], in: tab, surfaceMode: .survey)
        #expect(tab.survey.rowCounts == [3, 1])
        await workspace.metadataSaves.drainWrites()
        let current = try #require(tab.byID[f[1].id])
        workspace.setPicked(true, for: [current], in: tab, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        #expect(tab.survey.rowCounts == [4, 1])
        workspace.closePreview()
        workspace.showSurvey()
        #expect(tab.survey.rowCounts == nil)
        #expect(tab.survey.frames.map(\.id) == f.map(\.id))
        #expect(workspace.reviewUndoHistory.next(.redo) == nil)
        #expect(tab.arrangement == nil)
    }

    @Test func firstDragUsesPersistedSlotsAndUndoRestoresFilenameSort() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let f = fixture.photos
        workspace.makeArrangement(in: tab)
        #expect(workspace.moveArrangement([f[3].id], to: 0, in: tab))
        #expect(await workspace.flushArrangementSaves())
        let before = try #require(tab.arrangement)
        #expect(before.historyOrder == [f[3], f[0], f[1], f[2], f[4]].map(\.id))
        tab.sort = .filename
        workspace.resetArrangement(in: tab)
        workspace.changeFilters()
        fixture.seedTags([f[0], f[2], f[4]])
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        #expect(tab.survey.frames == [f[0], f[2], f[4]])
        try #require(workspace.moveSurveyPhotos(into: [[f[4].id], [f[0].id, f[2].id]], in: tab))
        await tab.arrangementTask?.value
        #expect(tab.survey.rowCounts == [1, 2])
        #expect(await workspace.flushArrangementSaves())
        #expect(tab.sort == .arrangement)
        #expect(tab.survey.frames == [f[4], f[0], f[2]])
        let expected = [f[3], f[4], f[1], f[0], f[2]].map(\.id)
        #expect(tab.arrangementIDs == expected)
        let key = try #require(tab.arrangementFolderIdentity)
        #expect(try await workspace.arrangementStore.load(for: key)?.historyOrder == expected)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(tab.sort == .filename)
        #expect(tab.arrangement == before)
        #expect(tab.survey.rowCounts == nil)
        #expect(tab.survey.frames == [f[0], f[2], f[4]])
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(tab.sort == .arrangement)
        #expect(tab.arrangementIDs == expected)
        #expect(tab.survey.rowCounts == [1, 2])
    }

    @Test func relaunchKeepsTheSavedArrangementAndTagsWhileTheSheetIsFiltered() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let f = fixture.photos
        let folder = tab.lease.url
        workspace.setPicked(true, for: [f[0], f[2], f[4]], in: tab, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        try #require(workspace.moveSurveyPhotos(into: [[f[4].id, f[0].id], [f[2].id]], in: tab))
        await tab.arrangementTask?.value
        if let save = workspace.flushPendingSaves() { #expect(await save.value) }
        workspace.closePreview()
        workspace.close(tab)
        let reopened = testWorkspace(supportDirectory: fixture.root.appending(path: "Support", directoryHint: .isDirectory))
        reopened.addTab(FolderLease(folder))
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        while let scan = restored.scanTask { await scan.value }
        while let load = restored.arrangementTask { await load.value }
        reopened.showSurvey()
        await restored.allRatingsTask?.value
        #expect(restored.sort == .arrangement)
        #expect(restored.survey.rowCounts == nil)
        #expect(restored.survey.frames.map(\.id) == [f[4].id, f[0].id, f[2].id])
        #expect(restored.survey.folderOrder.map(\.id) == [f[4], f[1], f[0], f[3], f[2]].map(\.id))
    }

    @Test func firstReverseDragSeedsTheEntireFolderEvenWhenTheSheetIsEmpty() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let f = fixture.photos
        tab.reverse = true
        fixture.seedTags([f[0], f[2], f[4]])
        workspace.showSurvey()
        workspace.setFilenameQuery("nothing-matches", in: tab)
        #expect(tab.visible.isEmpty)
        #expect(tab.survey.frames == [f[4], f[2], f[0]])
        #expect(!workspace.moveSurveyPhotos(into: [[f[4].id, f[0].id]], in: tab))
        try #require(workspace.moveSurveyPhotos(into: [[f[2].id, f[0].id], [f[4].id]], in: tab))
        await tab.arrangementTask?.value
        #expect(await workspace.flushArrangementSaves())
        #expect(tab.survey.folderOrder == [f[2], f[3], f[0], f[1], f[4]])
        #expect(tab.survey.frames == [f[2], f[0], f[4]])
    }

    @Test func hostedCanvasFitsJPEGsAndReturnsFromFullWindowInspectionWithPreferencesIntact() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab) = (fixture.workspace, fixture.tab)
        let f = fixture.photos
        fixture.seedTags(Array(f.prefix(4)))
        workspace.showSurvey()
        workspace.chooseSurvey(f[2].id)
        workspace.setFilenameQuery("portrait", in: tab)
        let frame = NSRect(x: 0, y: 0, width: 1040, height: 760)
        let window = CanvasWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace))
        host.frame = frame
        window.contentView = host
        workspace.windowRouter.register(window, as: .preview)
        defer { window.orderOut(nil); window.contentView = nil }
        func waitFor(_ test: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if test() { return true }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            return false
        }
        let target = PreviewMarkTarget(tab: tab, capture: f[2])
        try #require(await waitFor {
            let tiles = tab.survey.tiles
            return tiles.count == 4 && tiles[0].width < tiles[0].height && tiles[1].width > tiles[1].height &&
                workspace.previewPresentation.target == target && workspace.previewPresentation.image != nil
        })
        let commands = try #require(workspace.windowCommands(for: .preview))
        #expect(commands.presentation[.toggleDetails]?.isChecked == false)
        #expect(commands.presentation[.toggleFilmstrip]?.isChecked == false)
        #expect(commands.presentation[.toggleFolders]?.isChecked == false)
        #expect(fixture.key("=", .command, mode: .survey))
        try #require(await waitFor {
            tab.survey.isInspecting && workspace.previewSession?.magnification == .pixels &&
                workspace.previewSession?.candidateLoader.rendered?.captureID == f[2].id
        })
        #expect(fixture.key("-", .command, mode: .survey))
        try #require(await waitFor { !tab.survey.isInspecting && workspace.previewPresentation.target == target })
        workspace.reviewCommandAction(.togglePanels, surfaceMode: .survey).perform()
        try #require(await waitFor { commands.presentation[.toggleDetails]?.isChecked == true })
        workspace.reviewCommandAction(.togglePanels, surfaceMode: .survey).perform()
        try #require(await waitFor { commands.presentation[.toggleDetails]?.isChecked == false })
        workspace.setPreviewLayout(.single)
        try #require(await waitFor { commands.presentation[.toggleDetails]?.isChecked == true })
    }

    @Test(arguments: LightTableOrientation.allCases)
    func hostedDragPreviewsWithoutEditingAndCommitsOnlyTheFinalLayout(_ orientation: LightTableOrientation) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.setLightTableOrientation(orientation)
        fixture.seedTags(photos)
        workspace.showSurvey()
        workspace.chooseSurvey(photos[0].id)
        let frame = NSRect(x: 0, y: 0, width: 1120, height: 720)
        let window = CanvasWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace))
        host.frame = frame
        window.contentView = host
        workspace.windowRouter.register(window, as: .preview)
        defer { window.orderOut(nil); window.contentView = nil }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if tab.survey.tiles.count == photos.count, let first = tab.survey.tiles.first,
               first.width < first.height, workspace.previewPresentation.image != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let surface = try #require(descendants(host).compactMap { $0 as? SurveyPointerSurface.Surface }.first)
        #expect(surface.input?.orientation == orientation)
        let originalTiles = tab.survey.tiles
        try #require(originalTiles.count == photos.count)
        let first = try #require(tab.survey.tiles.first)
        let last = orientation.transpose(try #require(tab.survey.tiles.last))
        let size = orientation.transpose(surface.bounds.size)
        let start = CGPoint(x: first.midX, y: first.midY)
        let end = orientation.transpose(CGPoint(x: size.width / 2, y: size.height - 4))
        let groupEnd = orientation.transpose(CGPoint(x: size.width - 5, y: last.midY))
        func event(_ type: NSEvent.EventType, at p: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: surface.convert(p, to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let original = tab.survey.frames
        let previousSort = tab.sort
        let previousSelection = tab.selection
        surface.mouseDown(with: try event(.leftMouseDown, at: start))
        surface.mouseDragged(with: try event(.leftMouseDragged, at: groupEnd))
        let held = try #require(surface.input?.lift)
        #expect(held.changed)
        #expect(photos.indices.dropFirst().contains { held.slots[photos[$0].id] != originalTiles[$0] })
        surface.mouseDragged(with: try event(.leftMouseDragged, at: end))
        #expect(held.board.rows.last == [photos[0].id])
        #expect(tab.survey.frames == original && tab.survey.rowCounts == nil)
        #expect(tab.sort == previousSort && tab.selection == previousSelection)
        #expect(fixture.key("escape", mode: .survey))
        surface.mouseUp(with: try event(.leftMouseUp, at: end))
        #expect(surface.input?.lift == nil && tab.survey.cancelDrag == nil)
        #expect(tab.mode == .survey && tab.survey.frames == original && tab.survey.rowCounts == nil)
        #expect(tab.sort == previousSort && tab.selection == previousSelection && tab.arrangementTask == nil)

        surface.mouseDown(with: try event(.leftMouseDown, at: start))
        surface.mouseDragged(with: try event(.leftMouseDragged, at: groupEnd))
        surface.mouseDragged(with: try event(.leftMouseDragged, at: end))
        let preview = try #require(surface.input?.lift?.board)
        surface.mouseUp(with: try event(.leftMouseUp, at: end))
        await tab.arrangementTask?.value
        #expect(await workspace.flushArrangementSaves())
        #expect(tab.survey.frames.map(\.id) == preview.ids)
        #expect(tab.survey.rowCounts == preview.rows.map(\.count))
        #expect(tab.survey.cancelDrag == nil)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(tab.survey.frames == original && tab.survey.rowCounts == nil && tab.sort == previousSort)
    }

    private final class CanvasWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    @Test(arguments: LightTableOrientation.allCases)
    func surveyLeavesSpaceBetweenPhotosAndAlongTheDisplayEdges(_ orientation: LightTableOrientation) throws {
        let size = CGSize(width: 1800, height: 1200)
        let aspect: CGFloat = orientation == .rows ? 1.5 : 1 / 1.5
        let tiles = SurveyLayout.frames(aspects: Array(repeating: aspect, count: 4),
                                        in: orientation.transpose(size), orientation: orientation)
            .map(orientation.transpose)
        try #require(tiles.count == 4)
        let minimumGap: CGFloat = 36 - 0.001
        #expect(tiles[1].minX - tiles[0].maxX >= minimumGap)
        #expect(tiles[2].minY - tiles[0].maxY >= minimumGap)
        #expect(tiles[0].minX >= minimumGap && tiles[0].minY >= minimumGap)
        #expect(tiles[3].maxX <= size.width - minimumGap && tiles[3].maxY <= size.height - minimumGap)
    }

    @Test(arguments: LightTableOrientation.allCases)
    func eachGroupFitsUncroppedWithoutOverlap(_ orientation: LightTableOrientation) throws {
        for count in [1, 2, 3, 5, 6, 7, 32, 60, 100] {
            for size in [CGSize(width: 600, height: 840), CGSize(width: 1490, height: 750), CGSize(width: 320, height: 250)] {
                let ratios: [CGFloat] = (0..<count).map { [0.67, 1, 1.5, 2.4, 0.45][$0 % 5] }
                let tiles = SurveyLayout.frames(aspects: ratios, in: size, orientation: orientation)
                try #require(tiles.count == count)
                let areas = tiles.map { $0.width * $0.height }
                let smallest = try #require(areas.min())
                for (i, tile) in tiles.enumerated() {
                    #expect(tile.height > 0)
                    #expect(areas[i] <= smallest * 2.0001)
                    #expect(abs(tile.width / tile.height - ratios[i]) < 0.0001)
                    #expect(CGRect(origin: .zero, size: size).contains(tile))
                    #expect(!tiles.prefix(i).contains { $0.intersects(tile) })
                }
            }
        }
    }

    @Test func surveyInspectorEditsAndKeywordsAcceptSurveySurfaceEvenWhenContactSheetIsKey() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([photos[3], photos[4]])
        workspace.showSurvey()
        workspace.chooseSurvey(photos[3].id)
        await workspace.focusedMetadataTask?.value

        workspace.setFilenameQuery("portrait", in: tab)
        #expect(!tab.visible.contains(photos[3]))
        #expect(tab.focused == photos[0])
        workspace.surveyHasFocus = false
        #expect(workspace.activeReviewMode == .grid)
        #expect(workspace.focusedCapture == photos[0])

        #expect(workspace.editableInspectorCapture(photos[3], in: tab, surfaceMode: .survey) == photos[3])
        workspace.updateInspectorMetadata(photos[3], in: tab, surfaceMode: .survey) { $0.caption = "Table edit" }
        #expect(workspace.inspectorDraft(for: photos[3])?.value.caption == "Table edit")
        let keywords = workspace.updateInspectorKeywords("light, table", in: photos[3], tab: tab, surfaceMode: .survey)
        #expect(keywords == ["light", "table"])
    }

    @Test func surveyResetLayoutDefersDirtySelectionMetadataDepartureBeforeHidingPanels() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([photos[0], photos[1]])
        workspace.showSurvey()
        tab.selection = [photos[0].id, photos[1].id]

        let frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace))
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = host
        workspace.windowRouter.register(window, as: .preview)
        defer { window.orderOut(nil); window.contentView = nil; workspace.windowRouter.register(nil, as: .preview) }

        func waitFor(_ test: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if test() { return true }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            return false
        }

        try #require(await waitFor { workspace.windowCommands(for: .preview) != nil })
        let commands = try #require(workspace.windowCommands(for: .preview))
        workspace.reviewCommandAction(.togglePanels, surfaceMode: .survey).perform()
        try #require(await waitFor { commands.presentation[.toggleDetails]?.isChecked == true })

        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        workspace.editSelectionMetadata(.metadata(.caption), value: .text("Unsaved batch"))
        try #require(workspace.selectionMetadataSession(for: .init(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), captureIDs: [photos[0].id, photos[1].id]))?.isDirty == true)

        workspace.reviewCommandAction(.resetLayout, surfaceMode: .survey).perform()
        let departure = try #require(workspace.selectionMetadataState.departure)
        #expect(commands.presentation[.toggleDetails]?.isChecked == true)

        workspace.resolveSelectionMetadataDeparture(departure, decision: .discard)
        try #require(await waitFor { commands.presentation[.toggleDetails]?.isChecked == false })
    }

    @MainActor private struct Fixture {
        let root: URL
        let workspace: Workspace
        let tab: ReviewTab
        let photos: [PhotoCapture]

        init(firstAsTIFF: Bool = false, metadataClock: ReviewDebounceClock = .continuous) async throws {
            root = testTemporaryDirectory.appending(path: "Survey-" + UUID().uuidString)
            let folder = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (i, name) in ["A-portrait", "B-portrait", "C", "D", "E"].enumerated() {
                let width = i == 0 ? 320 : 720, height = 480
                let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.setFillColor(CGColor(red: CGFloat(i) / 5, green: 0.3, blue: 0.7, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                let tiff = firstAsTIFF && i == 0
                let type = tiff ? UTType.tiff : .jpeg
                let url = folder.appending(path: name + (tiff ? ".tif" : ".jpg"))
                let image = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(image, try #require(context.makeImage()), nil)
                try #require(CGImageDestinationFinalize(image))
            }
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory),
                                      metadataClock: metadataClock)
            workspace.transferWorkflow.reservations = [:]
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.addTab(FolderLease(folder))
            tab = try #require(workspace.activeTab)
            while let scan = tab.scanTask { await scan.value }
            await tab.allRatingsTask?.value
            photos = tab.visible
            try #require(photos.count == 5)
        }

        func seedTags(_ captures: [PhotoCapture]) {
            for capture in captures {
                var mark = workspace.marksStore.entry(for: capture.id).localMark ?? LocalMark()
                mark.picked = true
                workspace.marksStore.setLocalMark(mark, for: capture.id)
            }
            tab.updateVisible(marks: workspace.marksStore.displaySnapshot, ratings: workspace.ratings,
                              labels: workspace.reviewLabels)
        }

        func key(_ key: String, _ modifiers: ShortcutModifiers = [], mode: ReviewMode) -> Bool {
            workspace.routeReviewKey(.init(chord: .init(key: key, modifiers: modifiers)),
                                     surface: mode == .grid ? .grid : .canvas, mode: mode)
        }

        func close() {
            if workspace.activeTab === tab { workspace.close(tab) }
            try? FileManager.default.removeItem(at: root)
        }
    }
}

extension SurveyTests {
    @Test func openingContextMenuPreservesSelection() async throws {
        _ = NSApplication.shared
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags(photos)
        workspace.showSurvey()
        workspace.chooseSurvey(photos[0].id)
        workspace.chooseSurvey(photos[1].id, modifiers: .command)
        let selection = tab.selection, focus = tab.survey.focus
        try #require(selection.count == 2)
        let frame = NSRect(x: 0, y: 0, width: 600, height: 100)
        let window = CanvasWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let surface = SurveyPointerSurface.Surface(frame: frame)
        window.contentView = surface
        workspace.windowRouter.register(window, as: .preview)
        defer { window.contentView = nil }
        let tiles = photos.indices.map { CGRect(x: $0 * 100, y: 0, width: 98, height: 98) }
        surface.input = SurveyPointerSurface(workspace: workspace, tab: tab, photos: photos, tiles: tiles, orientation: .rows, lift: .constant(nil))
        let help = try #require(surface.photoToolTip(at: CGPoint(x: 240, y: 50))).accessibilityLabel
        #expect(help.contains(photos[2].filename))
        #expect(!help.contains(photos[0].filename))
        #expect(surface.photoToolTip(at: CGPoint(x: 199, y: 50)) == nil)
        #expect(surface.photoToolTip(at: CGPoint(x: 280, y: 80)) == nil)
        #expect(tab.selection == selection)
        #expect(tab.survey.focus == focus)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: surface.convert(CGPoint(x: 240, y: 50), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let menu = try #require(surface.menu(for: event))
        #expect(menu.numberOfItems > 0)
        #expect(tab.selection == selection)
        #expect(tab.survey.focus == focus)
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func thumbnailClickOnlyAsksWhenLeavingThePastedPhoto(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            w.showSurvey()
        }
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        let (a, c) = (photos[0], photos[2])
        w.select(a.id, surfaceMode: mode)
        await w.focusedMetadataTask?.value
        w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Pending"), creators: []))
        w.rememberMetadataPasteFields([.metadata(.caption)])
        w.pasteEditorialMetadata(surface: mode)
        let paste = try #require(w.editorialPastes[a.id])
        try #require(paste.draft.hasPendingChanges)

        let click = w.windowRouter.thumbnailClick
        click.begin(c, in: tab, mode: mode, workspace: w, window: window)
        #expect(tab.focused(in: mode) == c && tab.selection == [a.id])
        click.finish()
        #expect(w.selectionMetadataState.departure == nil && w.editorialPastes[a.id] === paste)

        click.begin(a, in: tab, mode: mode, workspace: w, window: window)
        w.clearSelection(surfaceMode: mode, keepingFocus: true)
        try #require(tab.selection.isEmpty && tab.focused(in: mode) == a)
        click.begin(c, in: tab, mode: mode, workspace: w, window: window)
        click.finish()
        let departure = try #require(w.selectionMetadataState.departure)
        #expect(tab.focused(in: mode) == a && tab.selection.isEmpty)
        w.resolveSelectionMetadataDeparture(departure, decision: .discard)
        #expect(tab.focused(in: mode) == c && tab.selection.isEmpty && tab.anchor == nil)
        #expect(!FileManager.default.fileExists(atPath: a.sidecar.path))
    }

    @Test(arguments: [ReviewMode.grid, .survey])
    func selectionChangesKeepingTheSamePasteTargetDoNotPrompt(mode: ReviewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        if mode == .survey {
            fixture.seedTags(photos)
            w.showSurvey()
            w.surveyHasFocus = true
        }
        let target = photos[0]
        w.select(target.id, surfaceMode: mode)
        await w.focusedMetadataTask?.value
        w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Pending"), creators: []))
        w.rememberMetadataPasteFields([.metadata(.caption)])
        w.pasteEditorialMetadata(surface: mode)
        let paste = try #require(w.editorialPastes[target.id])
        try #require(paste.draft.hasPendingChanges)
        w.select(target.id, surfaceMode: mode)
        try #require(w.selectionMetadataState.departure == nil)
        w.clearSelection(surfaceMode: mode, keepingFocus: true)
        try #require(w.selectionMetadataState.departure == nil && tab.selection.isEmpty)
        w.select(target.id, surfaceMode: mode)
        try #require(w.selectionMetadataState.departure == nil && tab.selection == [target.id])
        #expect(w.editorialPastes[target.id] === paste)
        w.select(photos[1].id, surfaceMode: mode)
        let departure = try #require(w.selectionMetadataState.departure)
        #expect(w.departureApplyAction(departure).isEnabled)
        w.resolveSelectionMetadataDeparture(departure, decision: .discard)
        #expect(tab.selection == [photos[1].id])
        #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
    }

    @Test func selectAllKeepsPicksOutsideTheOriginatingView() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, p) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([p[0], p[2]])
        w.showSurvey()
        w.setFilenameQuery("portrait", in: tab)
        tab.selection = [p[2].id]
        w.selectAll(surfaceMode: .grid)
        #expect(tab.selection == Set(p.prefix(3).map(\.id)))
        tab.selection = [p[1].id]
        w.selectAll(surfaceMode: .survey)
        #expect(tab.selection == Set(p.prefix(3).map(\.id)))
        tab.survey.isInspecting = true
        for command in [ShortcutCommand.deselectPhotos, .selectAllPhotos] {
            #expect(!w.reviewCommandAction(command, surfaceMode: .survey).isEnabled)
            #expect(w.reviewCommandAction(command, surfaceMode: .grid).isEnabled)
        }
    }

    @Test(arguments: [false, true])
    func inspectingLightTableAdvancesInItsOwnOriginalOrder(filtered: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, p) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([p[0], p[2], p[4]])
        w.preferences.autoAdvance = true
        w.showSurvey()
        if filtered { w.setFilenameQuery("B-portrait", in: tab) }
        tab.sort = .rating
        tab.survey.isInspecting = true
        tab.inspect(p[0].id, in: .survey)
        tab.selection = [p[1].id]
        try #require(tab.survey.frames.map(\.id) == [p[0].id, p[2].id, p[4].id])
        let save = try #require(w.rate(4, surfaceMode: .survey))
        #expect(tab.survey.focus == p[2].id)
        await save.value
        #expect(tab.survey.focus == p[2].id)
        #expect(tab.selection == [p[1].id])
        #expect(try await w.metadata.read(p[0].sidecar).metadata.rating == 4)
    }

    @Test func filmstripNamesOnePhotoAndStagesPasteWithoutChangingTheGroup() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, p) = (fixture.workspace, fixture.tab, fixture.photos)
        let session = PreviewSession()
        w.previewSession = session
        fixture.seedTags(p)
        w.showSurvey()
        w.surveyHasFocus = true
        tab.selection = [p[0].id, p[1].id]
        tab.anchor = p[0].id
        w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Copied"), creators: []))
        let menu = PhotoContextActions(workspace: w, tab: tab, capture: p[1], filmstrip: true)
        #expect(menu.captures == [p[1]])
        #expect(PhotoContextActions(workspace: w, tab: tab, capture: p[1]).captures == Array(p.prefix(2)))
        menu.perform(.pasteMetadata)
        await w.focusedMetadataTask?.value
        let deadline = ContinuousClock.now + .seconds(2)
        while w.editorialPastes.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        #expect(tab.survey.focus == p[1].id && tab.survey.isInspecting)
        #expect(w.editorialPastes.values.map(\.capture) == [p[1]])
        #expect(tab.selection == [p[0].id, p[1].id] && tab.anchor == p[0].id)
        w.discardEditorialPaste(for: p[1])

        // A late completion for the same frame must never fall back to the group.
        let clipboard = try #require(w.editorialClipboard)
        w.restoreSurvey()
        try #require(tab.editingTargets(in: .survey) == [p[0], p[1]])
        w.pasteAfterFocus(clipboard, to: p[1], in: .survey, tab: tab)
        #expect(w.editorialPastes.isEmpty)
        #expect(w.selectionMetadataSession?.draft.isPaste != true)
        #expect(p.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test func filteredCompareReferenceOpensUntilTheNextNavigation() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, p) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.mode = .compare
        tab.reference = p[2].id
        w.setFilenameQuery("portrait", in: tab)
        tab.selection = [p[0].id]
        try #require(tab.position[p[2].id] == nil && tab.reference == p[2].id)
        let menu = PhotoContextActions(workspace: w, tab: tab, capture: p[2])
        menu.perform(.showPreview)
        #expect(tab.mode == .preview && tab.focused == p[2])
        w.browsePhoto(p[1].id, in: tab, mode: .preview)
        #expect(tab.visible == Array(p.prefix(2)))
        #expect(tab.selection == [p[0].id] && tab.filenameQuery == "portrait")
    }

    @Test func lightTableSelectAllAgreesWithKeyboard() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags(Array(photos.prefix(3)))
        w.showSurvey()
        w.setFilenameQuery("nomatchforthisfile", in: tab)
        try #require(tab.visible.isEmpty && tab.survey.frames.count == 3)
        let results = CommandSearch.results(for: "select all", among: ShortcutCommand.allCases,
                                            bindings: w.shortcutLibrary.activePreset.bindings)
        let result = try #require(results.first { $0.command == .selectAllPhotos })
        let action = w.paletteAction(result, surfaceMode: .survey)
        action.perform()
        #expect(tab.selectedCaptures(in: .survey) == Array(photos.prefix(3)))
        tab.selection.removeAll()
        let keyboard = fixture.key("a", .command, mode: .survey)
        let actual = tab.selectedCaptures(in: .survey).count
        #expect(action.isEnabled)
        #expect(keyboard && actual == 3)
        await w.focusedMetadataTask?.value
    }

    @Test func lightTableKeysResolveEditsBeforeInspectingTheCurrentThumbnail() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let session = PreviewSession()
        workspace.previewSession = session
        fixture.seedTags(Array(photos.prefix(3)))
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        let selection = Set(photos.prefix(2).map(\.id))
        tab.selection = selection
        tab.anchor = photos[0].id
        tab.inspect(photos[1].id, in: .survey)
        #expect(fixture.key("rightArrow", mode: .survey))
        #expect(tab.survey.focused == photos[2] && tab.focused == photos[1])
        #expect(fixture.key("space", mode: .survey))
        #expect(tab.selection == selection.union([photos[2].id]))
        #expect(fixture.key("space", mode: .survey))
        #expect(tab.selection == selection && tab.anchor == photos[0].id)
        #expect(tab.survey.focused == photos[2])

        workspace.refreshSelectionMetadata(in: .survey)
        await workspace.selectionMetadataLoadTask?.value
        let draft = try #require(workspace.selectionMetadataSession(for: workspace.selectionMetadataScope(in: .survey)))
        workspace.editSelectionMetadata(.metadata(.headline), value: .text("Pending"), in: draft.scope)
        for key in ["\r", "\u{3}"] {
            try #require(draft.canSave)
            #expect(fixture.key(key, mode: .survey))
            let request = try #require(workspace.selectionMetadataState.departure)
            #expect(!tab.survey.isInspecting && draft.isDirty)
            workspace.resolveSelectionMetadataDeparture(request, decision: .discard)
            #expect(tab.survey.isInspecting && session.magnification == .pixels)
            #expect(tab.previewFocused == photos[2] && tab.selection == selection)
            #expect(!fixture.key("space", mode: .survey))
            #expect(!fixture.key(key, mode: .survey))
            #expect(fixture.key("escape", mode: .survey))
            #expect(!tab.survey.isInspecting && session.magnification == .fit)
            #expect(tab.survey.focused == photos[2] && tab.selection == selection)
            #expect(!draft.isDirty && draft.saveTask == nil)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Pending"), in: draft.scope)
        }
        workspace.discardSelectionMetadataEdits(in: draft.scope)
    }

    @Test func returnPreviewsSheetFocusWithoutDroppingLightTableSelections() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([photos[0], photos[2]])
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        try #require(tab.visible == Array(photos.prefix(2)))
        tab.selection = [photos[0].id, photos[2].id]
        tab.focus = photos[1].id
        let selection = tab.selection

        #expect(workspace.routeReviewKey(.init(chord: .init(key: "return")), surface: .grid, mode: .grid))
        #expect(tab.mode == .preview)
        #expect(tab.previewFocused == photos[1])
        #expect(tab.selection == selection)
        #expect(tab.selectedCaptures(in: .grid) == [photos[0]])
    }

    @Test func sheetCommandsExcludeIndependentLightTablePicksAndLaterResults() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags([photos[0], photos[2]])
        workspace.showSurvey()
        workspace.setFilenameQuery("portrait", in: tab)
        try #require(tab.visible == Array(photos.prefix(2)))
        tab.selection = [photos[0].id, photos[2].id]
        let next = tab.advanceAfterCaption(from: photos[0].id, surfaceMode: .grid) { _ in true }
        #expect(next == photos[1].id)
        #expect(tab.selection == [photos[1].id, photos[2].id])
        #expect(tab.anchor == photos[1].id)

        let action = workspace.reviewCommandAction(.selectAllPhotos, surfaceMode: .grid)
        try #require(action.isEnabled)
        workspace.setFilenameQuery("", in: tab)
        try #require(tab.visible.count == photos.count)
        action.perform()
        #expect(tab.selectedCaptures(in: .grid) == Array(photos.prefix(2)))
        await workspace.focusedMetadataTask?.value
    }

    @Test func tagActionCannotRetargetAChangedSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        tab.selection = [photos[0].id]
        let action = workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid)
        try #require(action.isEnabled)
        tab.selection = [photos[1].id]
        action.perform()
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(photos[0].sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
        #expect(!photos.dropFirst().contains { FileManager.default.fileExists(atPath: $0.sidecar.path) })
        #expect(tab.selection == [photos[1].id])
    }

    @Test func contextRatingWithBatchDraft() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        fixture.seedTags(photos)
        w.showSurvey()
        w.chooseSurvey(photos[0].id)
        w.chooseSurvey(photos[1].id, modifiers: .command)
        w.refreshSelectionMetadata(in: .survey)
        await w.selectionMetadataLoadTask?.value
        w.editSelectionMetadata(.metadata(.caption), value: .text("Unsaved batch"))
        try #require(w.hasUncommittedSelectionMetadata(in: tab.id))
        let selection = tab.selection
        let third = photos[2]
        let actions = PhotoContextActions(workspace: w, tab: tab, capture: third)
        let enabled = actions.entries.contains { entry in
            guard case .submenu(_, let items) = entry else { return false }
            return items.contains { item in
                if item.action == .rate4 { return item.enabled }
                return false
            }
        }
        try #require(enabled && actions.captures == [third])
        actions.perform(.rate4)
        await w.metadataSaves.drainWrites()
        let actual = try await w.metadata.read(third.sidecar).metadata.rating
        #expect(w.notice == nil)
        #expect(actual == 4)
        #expect(selection == tab.selection && w.hasUncommittedSelectionMetadata(in: tab.id))
        #expect(!FileManager.default.fileExists(atPath: photos[0].sidecar.path))
        #expect(!FileManager.default.fileExists(atPath: photos[1].sidecar.path))
        w.discardSelectionMetadata(in: tab.id)
    }

    @Test func delayedPasteKeepsTheGroupAcrossFocusChangesButRejectsNewTargetsOrClipboard() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let (a, b, c) = (photos[0], photos[1], photos[2])
        let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "Copied"), creators: [])
        w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg", snapshot: snapshot)
        tab.selection = [a.id, b.id]
        tab.focus = a.id
        let groupPaste = w.reviewCommandAction(.pasteMetadata, surfaceMode: .grid)
        try #require(groupPaste.isEnabled)
        tab.focus = c.id
        groupPaste.perform()
        let scope = try #require(w.selectionMetadataScope(in: .grid))
        #expect(scope.captureIDs == [a.id, b.id])
        #expect(w.selectionMetadataSession(for: scope)?.draft.isPaste == true)
        w.discardSelectionMetadataEdits(in: scope)

        tab.selection = []
        tab.focus = a.id
        w.loadFocusedMetadata()
        await w.focusedMetadataTask?.value
        let paste = w.reviewCommandAction(.pasteMetadata, surfaceMode: .grid)
        try #require(paste.isEnabled)
        tab.focus = b.id
        paste.perform()
        #expect(w.editorialPastes.isEmpty)

        tab.focus = a.id
        w.editorialClipboard = EditorialClipboard(sourceName: "Another.jpg", snapshot: snapshot)
        paste.perform()
        #expect(w.editorialPastes.isEmpty)
        #expect(w.reviewUndoHistory.next(.undo) == nil)
    }

    @Test func singlePhotoPasteWritesOnlyCheckedFieldsAtApply() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (w, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        let target = photos[0]
        tab.focus = target.id
        w.loadFocusedMetadata()
        await w.focusedMetadataTask?.value
        w.editorialClipboard = EditorialClipboard(sourceName: "Source.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Copied", credit: "Unchecked"), creators: []))
        w.rememberMetadataPasteFields([.metadata(.caption)])

        w.pasteEditorialMetadata(surface: .grid)
        try #require(w.editorialPastes[target.id]?.draft.checked == [.metadata(.caption)])
        #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))
        w.discardEditorialPaste(for: target)
        #expect(w.editorialPastes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target.sidecar.path))

        w.pasteEditorialMetadata(surface: .grid)
        let apply = w.metadataSaveAction(in: .grid, displayed: target)
        try #require(apply.isEnabled)
        apply.perform()
        await w.metadataSaves.drainWrites()
        let saved = try await w.metadata.read(target.sidecar).metadata
        #expect(saved.caption == "Copied")
        #expect(saved.credit == nil)
        #expect(photos.dropFirst().allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test func failedSinglePhotoPasteRetainsDraftForCorrection() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let (workspace, tab, photos) = (fixture.workspace, fixture.tab, fixture.photos)
        workspace.preferences.metadataWriteMode = .sidecar
        let target = photos[0]
        tab.choose(target.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        workspace.editorialClipboard = EditorialClipboard(
            sourceName: "Source.jpg",
            snapshot: .init(values: XMPMetadata(caption: "Retained paste", credit: "Unchecked"), creators: [])
        )
        workspace.rememberMetadataPasteFields([.metadata(.caption)])
        let paste = workspace.reviewCommandAction(.pasteMetadata, surfaceMode: .grid)
        try #require(paste.isEnabled)
        paste.perform()
        let staged = try #require(workspace.editorialPastes[target.id])

        // Introduce an external edit before Apply so the save fails on conflict.
        let external = XMPStore()
        _ = try await external.apply(.init(caption: .set("Outside edit")), to: target.sidecar, expected: .missing)

        let apply = workspace.metadataSaveAction(in: .grid, displayed: target)
        try #require(apply.isEnabled)
        apply.perform()
        await workspace.metadataSaves.drainWrites()

        // Failed paste must stay staged for correction and preserve the newer on-disk file.
        #expect(workspace.editorialPastes[target.id] === staged)
        #expect(staged.draft.checked == [.metadata(.caption)])
        #expect(try await external.read(target.sidecar).metadata.caption == "Outside edit")
        #expect(!FileManager.default.fileExists(atPath: photos[1].sidecar.path))
        workspace.discardEditorialPaste(for: target)
    }
}
