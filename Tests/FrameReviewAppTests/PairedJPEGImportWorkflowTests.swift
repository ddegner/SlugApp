import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct PairedJPEGImportWorkflowTests {
    nonisolated private static let nikonPath = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_NIKON_NEF"]

    @Test(arguments: [ReviewMode.grid, .preview, .compare])
    func importAndEmbedFollowTheEditorFromCommandThroughApply(mode: ReviewMode) async throws {
        try await withMetadataFrames(count: 2, writer: XMPStore()) { w, tab, frames, _ in
            let image = try #require(frames[1].pairedJPEGMetadataSource)
            let original = try await w.metadata.readJPEG(image)
            _ = try await w.metadata.embedJPEG(.init(caption: .set("On camera")), in: image, expected: original.version)
            let bytes = try Data(contentsOf: image.url)
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            tab.mode = mode
            if mode == .compare { tab.reference = photos[0].id }
            tab.focus = photos[1].id
            tab.selection = mode == .grid ? [] : [photos[0].id]
            let originalSelection = tab.selection
            let context = try #require(ReviewCommandContext(.importPairedJPEG, tab: tab, mode: mode))
            #expect(w.embeddingRequest(in: .jpeg, surfaceMode: mode)?.captures == [photos[1]])
            let action = w.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
            try #require(action.isEnabled)
            action.perform()
            let request = try #require(w.pairedJPEGImport)
            let review = try await w.preparePairedJPEGMetadataImport(.fillMissing, request: request)
            #expect(review.selection == [photos[1].id])
            tab.focus = photos[0].id
            #expect(!context.matches(tab, mode: mode))
            #expect(throws: BatchTemplateReviewError.self) { try w.applyBatchTemplate(review) }
            tab.focus = photos[1].id
            let execution = try w.applyBatchTemplate(review)
            w.pairedJPEGImport = nil
            await execution.waitForCompletion()
            #expect(try await w.metadata.read(photos[1].sidecar).metadata.caption == "On camera")
            #expect(!FileManager.default.fileExists(atPath: photos[0].sidecar.path))
            #expect(try Data(contentsOf: image.url) == bytes)
            #expect(tab.selection == originalSelection)
        }
    }

    @Test(arguments: [true, false])
    func reviewedImportKeepsJPEGAsSourceThroughPreviewAndStop(stop: Bool) async throws {
        try await withMetadataFrames(count: 1, writer: XMPStore()) { workspace, tab, frames, _ in
            let image = try #require(frames[0].raster)
            let original = try await workspace.metadata.readJPEG(image)
            _ = try await workspace.metadata.embedJPEG(.init(caption: .set("From camera")), in: image, expected: original.version)
            let bytes = try Data(contentsOf: image.url)
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let photo = try #require(photos.first)
            let jpeg = try #require(photo.pairedJPEGMetadataSource)
            tab.choose(photo.id, extending: false, toggling: false)
            let reviewed = try await workspace.preparePairedJPEGMetadataImport(.fillMissing)
            let batch = try workspace.applyBatchTemplate(reviewed)
            let edit = try #require(workspace.metadataSaves.acceptedEdits.first)
            #expect(!edit.writes(jpeg, in: photo))
            if stop { workspace.stopJob(batch.jobStatus) }
            var opened: [URL] = []
            let preview = workspace.openPhotosInPreview([photo], lease: tab.lease, application: tab.lease.url) { urls, _, _ in
                opened = urls
            }
            await batch.waitForCompletion()
            try await #require(preview).value
            let outcome = try #require(batch.result?.outcomes.first)
            #expect(outcome.files.map(\.url) == [photo.sidecar])
            #expect(outcome.files.map(\.outcome) == [stop ? .unattempted : .verified])
            #expect(batch.result?.stopped == stop)
            #expect(opened == [jpeg.url])
            #expect(try Data(contentsOf: jpeg.url) == bytes)
            if stop {
                #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            } else {
                let saved = try await workspace.metadata.read(photo.sidecar)
                #expect(saved.metadata.caption == "From camera")
            }
        }
    }

    @Test(arguments: [true, false])
    func marksTemplatesSelectionAndImportsHonorTheSameReservation(export: Bool) async throws {
        try await withMetadataFrames(count: 3, writer: XMPStore()) { workspace, tab, frames, _ in
            let reserved = frames[0]
            tab.focus = reserved.id
            tab.selection = [reserved.id, frames[1].id]
            let review = try await workspace.preparePairedJPEGMetadataImport(.fillMissing)
            let template = CaptionTemplate(caption: "Group caption")
            workspace.refreshSelectionMetadata(in: .grid)
            await workspace.selectionMetadataLoadTask?.value
            let session = try #require(workspace.selectionMetadataSession)
            let choice = try #require(BatchTemplateSelection(tab: tab))
            let selection: PhotoFileSelection
            if export {
                let draft = ExportDraft(source: tab.lease, captures: [reserved])
                selection = workspace.exports.reserve(draft, excluding: [], destination: nil)
            } else {
                selection = PhotoFileSelection([reserved], lease: tab.lease)
                workspace.transferWorkflow.admit([reserved])
            }
            #expect(!workspace.reviewCommandAction(.rate4, surfaceMode: .grid).isEnabled)
            #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .preview).writeProblem != nil)
            #expect(!workspace.canBeginPairedJPEGMetadataImport(in: .grid))
            #expect(workspace.batchTemplateConflict(for: choice) != nil)
            #expect(throws: BatchTemplateReviewError.self) { try workspace.applyBatchTemplate(review) }
            #expect(throws: BatchTemplateReviewError.self) { try workspace.startBatchTemplate(template, matching: choice) }
            #expect(workspace.canWriteMetadata(for: frames[2], in: tab))

            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Keep this draft"), in: session.scope)
            #expect(!workspace.metadataSaveAction(in: .grid).isEnabled)
            #expect(workspace.metadataSaves.acceptedEdits.isEmpty)
            if export { workspace.exports.release(selection) }
            else { workspace.transferWorkflow.releaseAdmission() }
            #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: .preview).writeProblem == nil)
            #expect(workspace.metadataSaveAction(in: .grid).isEnabled)
            // The editor can apply its own changes. A separately reviewed import cannot consume them.
            #expect(!workspace.canBeginPairedJPEGMetadataImport(in: .grid))
            #expect(throws: BatchTemplateReviewError.self) { try workspace.applyBatchTemplate(review) }
            #expect(session.isDirty)
            workspace.discardSelectionMetadataEdits(in: session.scope)
            #expect(workspace.canBeginPairedJPEGMetadataImport(in: .grid))
            #expect(workspace.batchTemplateConflict(for: choice) == nil)
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        }
    }

    @Test(arguments: [
        (MetadataTemplateField.common(.caption), """
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Caption</rdf:li>
              <rdf:li xml:lang="fr">Légende</rdf:li></rdf:Alt></dc:description>
            """, "Légende"),
        (MetadataTemplateField.common(.creator), """
            <dc:creator><rdf:Seq><rdf:li>Reporter</rdf:li><rdf:li>Contributor</rdf:li></rdf:Seq></dc:creator>
            """, "Contributor"),
        (MetadataTemplateField.rating, "<xmp:Rating>4.5</xmp:Rating>", "4.5"),
        (MetadataTemplateField.common(.headline), "<photoshop:Headline>News</photoshop:Headline>", "News")
    ])
    func retryingPairedImportSettlesOnlyItsVerifiedFields(field: MetadataTemplateField, property: String, expected: String) async throws {
        let failure = EmbeddingGate(failingCalls: [1])
        try await withMetadataFrames(count: 1, writer: XMPStore(), sidecars: XMPStore(beforePublish: failure.pause)) {
            workspace, tab, frames, _ in
            let jpeg = try #require(frames[0].raster?.url)
            let packet = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                                   xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
                    \(property)
                  </rdf:Description>
                </rdf:RDF></x:xmpmeta>
                """.utf8)
            let length = packet.count + 2
            var original = try Data(contentsOf: jpeg)
            original.insert(contentsOf: Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)]) + packet, at: 2)
            try original.write(to: jpeg)
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let photo = try #require(photos.first)
            tab.choose(photo.id, extending: false, toggling: false)

            let initial = try await workspace.preparePairedJPEGMetadataImport(.fillMissing)
            let first = try workspace.applyBatchTemplate(initial)
            await first.waitForCompletion()
            let entry = workspace.marksStore.entry(for: photo.id)
            try #require(entry.failedWrites[photo.sidecar]?.fields == [field])
            #expect(entry.failedWrites[photo.sidecar]?.needsSavedEmbedding == false)
            #expect(workspace.deliveryHandoffBlock(for: photo) != nil)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))

            let credit = XMPPatch(credit: .set("Agency"))
            workspace.marksStore.recordWrite(credit, for: photo.id, files: [(photo.sidecar, .failed)])
            let retry = try await workspace.preparePairedJPEGMetadataImport(.fillMissing)
            let second = try workspace.applyBatchTemplate(retry)
            await second.waitForCompletion()
            try #require(second.result?.isSuccessful == true)
            let xml = try String(contentsOf: photo.sidecar, encoding: .utf8)
            #expect(xml.contains(expected))
            #expect(try Data(contentsOf: jpeg) == original)
            #expect(entry.failedWrites[photo.sidecar]?.fields == [.common(.credit)])
            #expect(workspace.deliveryHandoffBlock(for: photo) != nil)
            workspace.marksStore.recordWrite(credit, for: photo.id, files: [(photo.sidecar, .verified)])
            #expect(entry.failedWrites.isEmpty)
            #expect(workspace.deliveryHandoffBlock(for: photo) == nil)
        }
    }

    @Test(.enabled(if: nikonPath != nil))
    func liveNikonGridAndDetailsAgreeBeforeAndAfterReviewedImport() async throws {
        let root = testTemporaryDirectory
            .appending(path: "frame-review-nikon-jpeg-import-" + UUID().uuidString, directoryHint: .isDirectory)
        let folder = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = URL(filePath: try #require(Self.nikonPath))
        let raw = folder.appending(path: "Pair.NEF")
        let jpeg = folder.appending(path: "Pair.jpg")
        try FileManager.default.copyItem(at: original, to: raw)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        let rawBytes = try Data(contentsOf: raw)
        let source = try makeJPEG(jpeg)
        let embedded = try await workspace.metadata.readJPEG(source)
        _ = try await workspace.metadata.embedJPEG(
            XMPPatch(rating: .set(5), label: .set("Purple"), caption: .set("JPEG caption")),
            in: source, expected: embedded.version
        )
        let jpegBytes = try Data(contentsOf: jpeg)
        let sidecar = folder.appending(path: "Pair.xmp")
        let missing = try await workspace.metadata.read(sidecar)
        _ = try await workspace.metadata.apply(XMPPatch(rating: .set(0), label: .clear), to: sidecar, expected: missing.version)

        workspace.refreshHistory()
        await workspace.historyTask?.value
        let tab = ReviewTab(lease: FolderLease(folder))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(folder) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        let capture = try #require(tab.captures.first)
        tab.choose(capture.id, extending: false, toggling: false)
        await workspace.loadViewportReviewMarks([capture], in: tab)
        #expect(workspace.ratings[capture.id] == 0)
        #expect(workspace.reviewLabels[capture.id]?.portable == "")
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        #expect(workspace.drafts[capture.id]?.baseline.rating == 0)
        #expect(workspace.drafts[capture.id]?.baseline.label == nil)

        workspace.beginPairedJPEGMetadataImport(in: .contactSheet)
        let request = try #require(workspace.pairedJPEGImport)
        let reviewed = try await workspace.preparePairedJPEGMetadataImport(.overwritePopulated, request: request)
        let preview = try #require(reviewed.targets.first?.jpegImport)
        #expect(preview.changes.contains { $0.field == "Caption" && $0.after == "JPEG caption" })
        #expect(try await workspace.metadata.read(sidecar).metadata.caption == nil)
        let work = try workspace.applyBatchTemplate(reviewed)
        workspace.pairedJPEGImport = nil
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        #expect(work.result?.isSuccessful == true)
        let confirmed = try await workspace.metadata.read(sidecar)
        #expect(confirmed.metadata.rating == 5)
        #expect(confirmed.metadata.label == "Purple")
        #expect(confirmed.metadata.caption == "JPEG caption")
        #expect(try Data(contentsOf: raw) == rawBytes)
        #expect(try Data(contentsOf: jpeg) == jpegBytes)
        await workspace.focusedMetadataTask?.value
        workspace.loadFocusedMetadata(force: true)
        await workspace.focusedMetadataTask?.value
        #expect(workspace.ratings[capture.id] == 5)
        #expect(workspace.reviewLabels[capture.id]?.portable == "Purple")
        #expect(workspace.drafts[capture.id]?.baseline.rating == 5)
        #expect(workspace.drafts[capture.id]?.baseline.caption == "JPEG caption")
        workspace.close(tab)
    }

    @Test(arguments: [ReviewMode.grid, .preview, .compare])
    func delayedImportActionForARejectsPresentationAfterEditorChangesToBAndAppliesOnlyAWhenUnchanged(mode: ReviewMode) async throws {
        try await withMetadataFrames(count: 4, writer: XMPStore()) { workspace, tab, frames, _ in
            for (index, caption) in [(0, "Camera A"), (1, "Camera B")] {
                let jpeg = try #require(frames[index].pairedJPEGMetadataSource)
                let original = try await workspace.metadata.readJPEG(jpeg)
                _ = try await workspace.metadata.embedJPEG(.init(caption: .set(caption)), in: jpeg, expected: original.version)
            }
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let (a, b, c, d) = (photos[0], photos[1], photos[2], photos[3])
            let jpegABytes = try Data(contentsOf: try #require(a.pairedJPEGMetadataSource).url)
            let jpegBBytes = try Data(contentsOf: try #require(b.pairedJPEGMetadataSource).url)
            let jpegCBytes = try Data(contentsOf: try #require(c.pairedJPEGMetadataSource).url)

            tab.mode = mode
            if mode == .compare { tab.reference = c.id }
            tab.focus = a.id
            tab.selection = mode == .grid ? [a.id] : [c.id]

            // Capture delayed actions for A (menu/shortcut route + Find Commands route).
            let commandAction = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
            let paletteResult = try #require(CommandSearch.results(for: "import paired", among: [.importPairedJPEG], bindings: [:]).first)
            let paletteAction = workspace.paletteAction(paletteResult, surfaceMode: mode)
            try #require(commandAction.isEnabled && paletteAction.isEnabled)

            // Change editor target from A to B BEFORE performing the action.
            tab.focus = b.id
            if mode == .grid { tab.selection = [b.id] }
            commandAction.perform()
            #expect(workspace.pairedJPEGImport == nil)
            paletteAction.perform()
            #expect(workspace.pairedJPEGImport == nil)
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(photos.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })

            // Resolving a valid import for A, then setting tab.isLoading = true while retaining the same
            // photos and lease, must block the delayed action without opening a sheet or creating work;
            // a fresh action must succeed once loading ends.
            tab.focus = a.id
            tab.selection = mode == .grid ? [a.id] : [c.id]
            let beforeLoading = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
            try #require(beforeLoading.isEnabled)
            tab.isLoading = true
            beforeLoading.perform()
            #expect(workspace.pairedJPEGImport == nil)
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(!workspace.canBeginPairedJPEGMetadataImport(in: mode))
            tab.isLoading = false

            // In grid mode with A and B selected and C focused, moving focus alone (C -> D) must NOT invalidate [A, B].
            if mode == .grid {
                tab.selection = [a.id, b.id]
                tab.focus = c.id
                let groupAction = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: .grid)
                try #require(groupAction.isEnabled)
                tab.focus = d.id
                groupAction.perform()
                let groupRequest = try #require(workspace.pairedJPEGImport)
                #expect(groupRequest.input.selected == [a, b])
                workspace.pairedJPEGImport = nil
            }

            // Valid import for A through Apply writes only A's sidecar and leaves A's JPEG, B, and C untouched.
            tab.focus = a.id
            tab.selection = mode == .grid ? [a.id] : [c.id]
            let freshAction = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
            try #require(freshAction.isEnabled)
            freshAction.perform()
            let request = try #require(workspace.pairedJPEGImport)
            #expect(request.input.selected == [a])
            let review = try await workspace.preparePairedJPEGMetadataImport(.fillMissing, request: request)
            let execution = try workspace.applyBatchTemplate(review)
            workspace.pairedJPEGImport = nil
            await execution.waitForCompletion()

            #expect(execution.result?.isSuccessful == true)
            #expect(try await workspace.metadata.read(a.sidecar).metadata.caption == "Camera A")
            #expect(!FileManager.default.fileExists(atPath: b.sidecar.path))
            #expect(!FileManager.default.fileExists(atPath: c.sidecar.path))
            #expect(try Data(contentsOf: try #require(a.pairedJPEGMetadataSource).url) == jpegABytes)
            #expect(try Data(contentsOf: try #require(b.pairedJPEGMetadataSource).url) == jpegBBytes)
            #expect(try Data(contentsOf: try #require(c.pairedJPEGMetadataSource).url) == jpegCBytes)
        }
    }

    @Test func staleReviewedImportCannotBeAppliedToAReplacementPhoto() async throws {
        try await withMetadataFrames(count: 1, writer: XMPStore()) { workspace, tab, frames, _ in
            let jpeg = try #require(frames[0].pairedJPEGMetadataSource)
            let original = try await workspace.metadata.readJPEG(jpeg)
            _ = try await workspace.metadata.embedJPEG(.init(caption: .set("Original camera")), in: jpeg, expected: original.version)
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let photo = try #require(photos.first)
            tab.choose(photo.id, extending: false, toggling: false)

            let action = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            let request = try #require(workspace.pairedJPEGImport)
            let review = try await workspace.preparePairedJPEGMetadataImport(.fillMissing, request: request)

            // Replace the JPEG on disk with a different file at the same path and rescan.
            let replacementURL = jpeg.url
            try Data("Replacement bytes with different size".utf8).write(to: photo.primary.url)
            let replacementBytes = try Data(contentsOf: photo.primary.url)
            let jpegBytes = try Data(contentsOf: replacementURL)
            let rescanned = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(rescanned, complete: true, marks: [:], ratings: [:])

            #expect(throws: BatchTemplateReviewError.self) { try workspace.applyBatchTemplate(review) }
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            #expect(try Data(contentsOf: photo.primary.url) == replacementBytes)
            #expect(try Data(contentsOf: replacementURL) == jpegBytes)
        }
    }

    @Test func allThreeMetadataCommandsAndExportAgreeAcrossSelectionFocusAndInspectionRoutes() async throws {
        try await withMetadataFrames(count: 3, writer: XMPStore()) { workspace, tab, frames, _ in
            for frame in frames {
                _ = try await workspace.metadata.apply(.init(rating: .set(3)), to: frame.sidecar, expected: .missing)
            }
            let photos = try await scanTestCaptures(in: tab.lease.url)
            tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
            let (a, b, c) = (photos[0], photos[1], photos[2])
            for photo in photos {
                var mark = workspace.marksStore.entry(for: photo.id).localMark ?? LocalMark()
                mark.picked = true
                workspace.marksStore.setLocalMark(mark, for: photo.id)
            }
            workspace.editorialClipboard = EditorialClipboard(
                sourceName: "Source.jpg",
                snapshot: .init(values: XMPMetadata(caption: "Matrix paste"), creators: [])
            )
            workspace.rememberMetadataPasteFields([.metadata(.caption)])

            let importSearch = try #require(CommandSearch.results(for: "import paired", among: [.importPairedJPEG], bindings: [:]).first)
            let embedSearch = try #require(CommandSearch.results(for: "embed jpeg", among: [.embedJPEG], bindings: [:]).first)
            let pasteSearch = try #require(CommandSearch.results(for: "paste metadata", among: [.pasteMetadata], bindings: [:]).first)

            // 1. Contact Sheet & Light Table overview: A and B selected, C focused -> [A, B] in display order.
            for mode in [ReviewMode.grid, .survey] {
                if mode == .survey { workspace.showSurvey(); tab.survey.isInspecting = false }
                else { tab.mode = .grid }
                tab.selection = [a.id, b.id]
                tab.focus = c.id
                if mode == .survey { tab.survey.focus = c.id }
                workspace.refreshSelectionMetadata(in: mode)
                await workspace.selectionMetadataLoadTask?.value

                #expect(tab.editingTargets(in: mode) == [a, b])
                #expect(workspace.selectionMetadataScope(in: mode)?.captureIDs == [a.id, b.id])
                #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: mode)?.captures == [a, b])
                #expect(workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(importSearch, surfaceMode: mode).isEnabled)
                #expect(workspace.reviewCommandAction(.embedJPEG, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(embedSearch, surfaceMode: mode).isEnabled)
                #expect(workspace.reviewCommandAction(.pasteMetadata, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(pasteSearch, surfaceMode: mode).isEnabled)
                #expect(workspace.exportAction(in: mode).isEnabled)
                #expect(workspace.selection(in: mode) == [a, b])

                let menuOnA = PhotoContextActions(workspace: workspace, tab: tab, capture: a,
                                                  window: mode == .grid ? .contactSheet : .preview)
                #expect(menuOnA.captures == [a, b])
            }

            // 2. Empty selection, C focused among thumbnails -> [C], selection stays empty, Export stays disabled.
            for mode in [ReviewMode.grid, .survey] {
                if mode == .survey { workspace.showSurvey(); tab.survey.isInspecting = false }
                else { tab.mode = .grid }
                tab.selection = []
                tab.focus = c.id
                if mode == .survey { tab.survey.focus = c.id }
                workspace.loadFocusedMetadata()
                await workspace.focusedMetadataTask?.value

                #expect(tab.editingTargets(in: mode) == [c])
                #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab, mode: mode).capture == c)
                #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: mode)?.captures == [c])
                #expect(workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(importSearch, surfaceMode: mode).isEnabled)
                #expect(workspace.reviewCommandAction(.embedJPEG, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(embedSearch, surfaceMode: mode).isEnabled)
                #expect(workspace.reviewCommandAction(.pasteMetadata, surfaceMode: mode).isEnabled)
                #expect(workspace.paletteAction(pasteSearch, surfaceMode: mode).isEnabled)
                #expect(!workspace.exportAction(in: mode).isEnabled)
                #expect(tab.selection.isEmpty)
            }

            // 3. Empty selection, no focus -> all three disabled with consistent disabled reasons across routes.
            tab.mode = .grid
            tab.selection = []
            tab.focus = nil
            for (cmd, search) in [(ShortcutCommand.importPairedJPEG, importSearch), (.embedJPEG, embedSearch), (.pasteMetadata, pasteSearch)] {
                let menuAction = workspace.reviewCommandAction(cmd, surfaceMode: .grid)
                let palAction = workspace.paletteAction(search, surfaceMode: .grid)
                #expect(!menuAction.isEnabled && !palAction.isEnabled)
                #expect(menuAction.disabledReason == palAction.disabledReason)
                #expect(menuAction.disabledReason != nil)
            }

            // 4. Inspecting C in Preview, Compare (with A pinned), and Light Table inspection while A & B remain selected:
            //    Import, Embed, and Paste target [C] alone; selection-only Export control case still targets [A, B]!
            for mode in [ReviewMode.preview, .compare, .survey] {
                tab.selection = [a.id, b.id]
                if mode == .survey {
                    workspace.showSurvey()
                    tab.survey.isInspecting = true
                    tab.survey.focus = c.id
                } else {
                    tab.mode = mode
                    if mode == .compare { tab.reference = a.id }
                    tab.focus = c.id
                }
                workspace.loadFocusedMetadata()
                await workspace.focusedMetadataTask?.value

                #expect(tab.editingTargets(in: mode) == [c])
                #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: mode)?.captures == [c])
                let importAct = workspace.reviewCommandAction(.importPairedJPEG, surfaceMode: mode)
                let importPal = workspace.paletteAction(importSearch, surfaceMode: mode)
                try #require(importAct.isEnabled && importPal.isEnabled)
                importAct.perform()
                let req = try #require(workspace.pairedJPEGImport)
                #expect(req.input.selected == [c])
                workspace.pairedJPEGImport = nil

                let pasteAct = workspace.reviewCommandAction(.pasteMetadata, surfaceMode: mode)
                let pastePal = workspace.paletteAction(pasteSearch, surfaceMode: mode)
                try #require(pasteAct.isEnabled && pastePal.isEnabled)
                pasteAct.perform()
                #expect(workspace.editorialPastes.keys.sorted() == [c.id])
                workspace.discardEditorialPaste(for: c)

                // Control case: Export remains selection-only ([A, B]) while C is inspected!
                #expect(workspace.exportAction(in: mode).isEnabled)
                #expect(workspace.selection(in: mode) == [a, b])
                #expect(tab.selection == [a.id, b.id])
            }
        }
    }

    private func makeJPEG(_ url: URL) throws -> PhotoFile {
        let imageContext = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(imageContext.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return try #require(PhotoFile(url: url, kind: .raster))
    }
}
