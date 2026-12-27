import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct MetadataDraftRecoveryTests {
    @Test func inspectorWithholdsAnOlderCleanDraftDuringASidecarReload() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let draft = try #require(workspace.inspectorDraft(for: capture))
        let signature = try #require(workspace.draftStore.session(for: capture.id).revision)
        defer { if let tab = workspace.activeTab { workspace.close(tab) } }

        _ = try await workspace.metadata.apply(XMPPatch(caption: .set("New external caption")),
                                               to: capture.sidecar, expected: draft.snapshot.version,
                                               sourceFiles: [capture.primary])
        var refreshed: PhotoCapture?
        for try await batch in PhotoLibrary.scan(fixture.photos) where batch.isComplete {
            refreshed = batch.captures.first
        }
        let updated = try #require(refreshed)
        #expect(updated.id == capture.id)
        #expect(updated.primary == capture.primary)
        #expect(updated.files != capture.files)

        await workspace.focusedMetadataTask?.value
        workspace.draftStore.setDraft(draft, for: capture.id)
        workspace.draftStore.session(for: capture.id).revision = signature
        workspace.focusedMetadataRequest = FocusedMetadataRequest(captureID: updated.id, revision: "test reload")
        #expect(workspace.inspectorDraft(for: updated) == nil)

        workspace.updateMetadata(capture) { $0.caption = "An unsaved edit" }
        #expect(workspace.inspectorDraft(for: updated)?.value.caption == "An unsaved edit")
    }

    @Test func revertingAnInspectorEditCancelsItsAutosaveAndUndoEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Temporary" }
        let action = try #require(workspace.reviewUndoHistory.next(.undo))
        #expect(workspace.hasScheduledMetadataAutosave(for: capture))
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
        let progress = workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.workflow == .saveMetadata }
        #expect(progress.map(\.message) == ["A.jpg"])
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning == nil)
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = nil }
        #expect(!workspace.hasScheduledMetadataAutosave(for: capture))
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
        #expect(workspace.draftStore.autosaves.isEmpty)
        #expect(action.settled)
        #expect(workspace.reviewUndoHistory.next(.undo) == nil)
        try await workspace.flushMetadataAutosaves(for: [capture])
        try await flush(workspace)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
    }

    @Test func imageWarningsNameEachDestinationWithoutAssumingASidecarWasSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, photo) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        let raw = fixture.photos.appending(path: "A.ARW")
        let issues: [URL: MetadataWriteIssue] = [
            photo.primary.url: .init(message: "Embedding was not attempted.", publicationUncertain: false),
            raw: .init(message: "Check the original before writing again.", publicationUncertain: true)
        ]
        workspace.marksStore.entry(for: photo.id).failedWrites = issues
        let snapshot = InspectorPresentationSnapshot(workspace: workspace, tab: tab)
        let warning = try #require(snapshot.save?.warning)
        #expect(warning.contains("A.ARW") && warning.contains("unconfirmed"))
        #expect(warning.contains("A.jpg · Embedding was not attempted."))
        #expect(!warning.contains("XMP"))
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
        #expect(snapshot.availableDraft != nil)
        #expect(workspace.marksStore.entry(for: photo.id).failedWrites == issues)
        #expect(!workspace.metadataSaves.hasWork)
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
    }

    @Test func editingKeywordsSplitsCommasAndPreservesUntouchedEntriesThroughTheSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (initial, unmodified) = try await fixture.open()
        initial.close(try #require(initial.activeTab))

        let store = XMPStore()
        let old = try await store.readJPEG(unmodified.primary)
        let original = ["Washington, D.C.", "Desk ownership", "Two\nlines"]
        _ = try await store.embedJPEG(XMPPatch(keywords: .replace(original)),
                                      in: unmodified.primary, expected: old.version)

        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        let draft = try #require(workspace.drafts[capture.id])
        #expect(draft.value.keywords == original)
        #expect(!draft.isDirty)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        workspace.updateMetadata(capture) { $0.caption = "Caption edit only" }
        workspace.saveMetadata(capture)
        try await flush(workspace)
        let captionOnly = try await store.read(capture.sidecar)
        #expect(!captionOnly.hasExplicitKeywords)
        #expect(workspace.drafts[capture.id]?.value.keywords == original)

        let input = [
            FlatKeywordInput.editorText([original[0]]), "Cambridge, MA,\ntwo\nlines",
            FlatKeywordInput.editorText([original[2]])
        ].joined(separator: ", ")
        let edited = try #require(FlatKeywordInput.parseEditorText(input))
        let updated = try #require(workspace.focusedCapture)
        #expect(updated.id == capture.id)
        workspace.updateMetadata(updated) { $0.keywords = edited }
        workspace.saveMetadata(updated)
        try await flush(workspace)

        let saved = try await store.read(capture.sidecar)
        let expected = ["Washington, D.C.", "Cambridge", "MA", "two\nlines", "Two\nlines"]
        #expect(saved.metadata.keywords == expected)
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(reopened.drafts[restoredCapture.id]?.value.keywords == expected)
    }

    @Test(arguments: ["<rdf:li xml:lang=\"fr\">Légende</rdf:li>", "", "<rdf:li xml:lang=\"x-default\"/>"])
    func focusedMetadataAndBatchPreviewRespectSidecarFieldPresence(captionAlternative: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (original, capture) = try await fixture.open()
        original.close(try #require(original.activeTab))

        let store = XMPStore()
        let existing = try await store.readJPEG(capture.primary)
        _ = try await store.embedJPEG(XMPPatch(
            caption: .set("Embedded caption"), headline: .set("Embedded headline"),
            iptc: [.objectTitle: .set(.text("Embedded title")), .city: .set(.text("Boston"))]
        ), in: capture.primary, expected: existing.version)
        try Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
            <dc:description><rdf:Alt>\(captionAlternative)</rdf:Alt></dc:description>
            <dc:title><rdf:Seq><rdf:li>Malformed title</rdf:li></rdf:Seq></dc:title>
            <photoshop:Headline>Sidecar headline</photoshop:Headline>
          </rdf:Description>
        </rdf:RDF>
        """.utf8).write(to: capture.sidecar)

        let (workspace, focused) = try await fixture.open()
        defer { if let tab = workspace.activeTab { workspace.close(tab) } }
        let draft = try #require(workspace.drafts[focused.id])
        #expect((draft.value.caption ?? "").isEmpty)
        #expect(draft.value.iptc[.objectTitle] == nil)
        #expect(draft.value.headline == "Sidecar headline")
        #expect(draft.value.iptc[.city] == .text("Boston"))
        #expect(!draft.isDirty)

        let plan = try await store.planSidecarWrite(
            XMPPatch(caption: .set("New caption"), captionPlacement: .append), to: focused.sidecar,
            sourceFiles: [focused.primary], inheritingKeywordsFrom: focused.primary, includePreview: true
        )
        let preview = try #require(plan.preview)
        #expect(preview.before == draft.value)
        #expect(preview.after.caption == "New caption")
        #expect(preview.after.iptc[.objectTitle] == nil)
        #expect(preview.after.iptc[.city] == .text("Boston"))

        let saved = try await store.apply(plan)
        #expect(saved.metadata.caption == "New caption")
        let xml = try XMLDocument(contentsOf: focused.sidecar, options: [.nodeLoadExternalEntitiesNever])
        let french = try xml.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[@xml:lang='fr']")
        #expect(french.compactMap(\.stringValue) == (captionAlternative.contains("xml:lang=\"fr\"") ? ["Légende"] : []))
        let title = try xml.nodes(forXPath: "//*[local-name()='title']/*[local-name()='Seq']/*[local-name()='li']")
        #expect(title.compactMap(\.stringValue) == ["Malformed title"])
    }

    @Test(arguments: [MetadataReadOrder.sidecarJPEGRAW, .jpegSidecarRAW])
    func gridAndInspectorKeepUnreadableRatingsDistinctFromAbsentRatings(_ order: MetadataReadOrder) async throws {
        try await withMetadataFrames(count: 1, paired: false, writer: XMPStore()) { workspace, tab, photos, _ in
            workspace.preferences.metadataReadOrder = order
            let original = photos[0]
            let id = original.id
            @MainActor func replaceSidecar(rating: String?, label: String) async throws -> PhotoCapture {
                let attribute = rating.map { "xmp:Rating=\"\($0)\"" } ?? ""
                let packet = """
                    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                      <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                        \(attribute) xmp:Label="\(label)"/>
                    </rdf:RDF>
                    """
                try Data(packet.utf8).write(to: original.sidecar, options: .atomic)
                let current = try await scanTestCaptures(in: tab.lease.url)
                tab.replaceCaptures(current, complete: true, marks: [:], ratings: workspace.ratings)
                return try #require(tab.byID[id])
            }

            let initial = try await replaceSidecar(rating: "4", label: "Red")
            await workspace.loadViewportReviewMarks([initial], in: tab)
            try #require(workspace.ratings[id] == 4)
            tab.enabledRatings = [4]
            let damaged = try await replaceSidecar(rating: "bad rating", label: "Blue")
            tab.choose(id, extending: false, toggling: false)
            await workspace.loadViewportReviewMarks([damaged], in: tab)
            #expect(workspace.ratings[id] == 4 && tab.visible == [damaged])
            #expect(workspace.reviewLabels[id]?.portable == "Blue")
            #expect(workspace.ratingVersions[id] == nil)
            workspace.loadFocusedMetadata(force: true)
            await workspace.focusedMetadataTask?.value
            #expect(workspace.sidecarWriteProblem(for: damaged) != nil)
            #expect(workspace.ratings[id] == 4 && tab.visible == [damaged])
            #expect(workspace.reviewLabels[id]?.portable == "Blue")

            let absent = try await replaceSidecar(rating: nil, label: "Blue")
            await workspace.loadViewportReviewMarks([absent], in: tab)
            #expect(workspace.ratings[id] == 0 && tab.visible.isEmpty)
            let repaired = try await replaceSidecar(rating: "4", label: "Green")
            await workspace.loadViewportReviewMarks([repaired], in: tab)
            #expect(workspace.ratings[id] == 4 && tab.visible == [repaired])
            #expect(workspace.reviewLabels[id]?.portable == "Green")
        }
    }

    @Test func focusedMetadataShowsReadableFieldsFromASidecarThatCannotBeWritten() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let (original, capture) = try await fixture.open()
        original.close(try #require(original.activeTab))

        let store = XMPStore()
        let existing = try await store.readJPEG(capture.primary)
        _ = try await store.embedJPEG(XMPPatch(rating: .set(4), label: .set("Red"), caption: .set("Embedded caption")),
                                      in: capture.primary, expected: existing.version)
        let sidecar = Data("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmp:Rating="bad rating" xmp:Label="Blue" photoshop:Headline="Readable headline">
            <dc:description><rdf:Bag><rdf:li>Malformed caption</rdf:li></rdf:Bag></dc:description>
          </rdf:Description>
        </rdf:RDF>
        """.utf8)
        try sidecar.write(to: capture.sidecar)

        let (workspace, focused) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        let draft = try #require(workspace.drafts[focused.id])
        #expect(draft.value.headline == "Readable headline")
        #expect(draft.value.caption == nil)
        #expect(draft.value.rating == nil)
        #expect(draft.value.label == "Blue")
        let strictError = XMPStoreError.unsupportedProperty("xmp:Rating")
        #expect(workspace.sidecarWriteProblem(for: focused) == strictError.localizedDescription)
        #expect(!workspace.canWriteMetadata(for: focused, in: tab))

        workspace.select(focused.id)
        let generation = workspace.metadataSaves.generations[focused.id]
        workspace.notice = nil
        workspace.rate(4)
        #expect(workspace.notice?.contains(strictError.localizedDescription) == true)
        #expect(workspace.marksStore.entry(for: focused.id).queuedRating == nil)
        #expect(!workspace.metadataPending.contains(focused.id))
        #expect(workspace.metadataSaves.write(for: focused.id) == nil)
        #expect(workspace.metadataSaves.generations[focused.id] == generation)

        workspace.notice = nil
        #expect(workspace.setLabel(.red) == nil)
        #expect(workspace.notice?.contains(strictError.localizedDescription) == true)
        #expect(workspace.marksStore.entry(for: focused.id).queuedRating == nil)
        #expect(!workspace.metadataPending.contains(focused.id))
        #expect(workspace.metadataSaves.write(for: focused.id) == nil)
        #expect(workspace.metadataSaves.generations[focused.id] == generation)

        let fastMarks = try await store.readReviewMarks(for: [focused])
        let fastMark = try #require(fastMarks.first ?? nil)
        #expect(fastMark.rating == draft.value.rating)
        #expect(fastMark.unreadable == [.rating])
        #expect(fastMark.label == draft.value.label)
        await #expect(throws: strictError) {
            try await store.planSidecarWrite(XMPPatch(headline: .set("Replacement headline")), to: focused.sidecar,
                                             sourceFiles: [focused.primary], includePreview: true)
        }
        #expect(try Data(contentsOf: focused.sidecar) == sidecar)

        let next = try #require(tab.visible.first { $0.filename == "B.jpg" })
        workspace.select(next.id)
        let repair = String(decoding: sidecar, as: UTF8.self)
            .replacingOccurrences(of: "bad rating", with: "2")
            .replacingOccurrences(of: "<rdf:Bag><rdf:li>Malformed caption</rdf:li></rdf:Bag>", with: "Repaired caption")
        try Data(repair.utf8).write(to: focused.sidecar, options: .atomic)
        workspace.refresh()
        try await waitUntil { tab.byID[focused.id] != focused }
        let repaired = try #require(tab.byID[focused.id])
        #expect(workspace.focusedCapture?.id == next.id)
        #expect(workspace.sidecarWriteProblem(for: repaired) == nil)
        #expect(workspace.canWriteMetadata(for: repaired, in: tab))
    }

    @Test func saveAndNextWritesTheCurrentKeywordInputOnlyToItsOriginalFrame() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        let next = try #require(tab.visible.first { $0.filename == "B.jpg" })

        let edited = try #require(FlatKeywordInput.parseEditorText("Cambridge, MA"))
        workspace.updateMetadata(capture) { $0.keywords = edited }

        var advancedTo: String?
        workspace.saveMetadata(capture, advance: true) { advancedTo = $0 }
        try await flush(workspace)
        await workspace.focusedMetadataTask?.value

        let first = try await workspace.metadata.read(capture.sidecar)
        #expect(first.metadata.keywords == ["Cambridge", "MA"])
        #expect(advancedTo == next.id)
        #expect(workspace.focusedCapture?.id == next.id)
        let nextDraft = try #require(workspace.drafts[next.id])
        #expect(nextDraft.value.keywords.isEmpty)
        #expect(!nextDraft.isDirty)
        #expect(!FileManager.default.fileExists(atPath: next.sidecar.path))
    }

    @Test func saveAndNextAdvancesWithBothMetadataWritesBlocked() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let sidecarStarted = OSAllocatedUnfairLock(initialState: false)
        let embedStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseSidecar = DispatchSemaphore(value: 0)
        let releaseImage = DispatchSemaphore(value: 0)
        let sidecarWriter = XMPStore {
            sidecarStarted.withLock { $0 = true }
            guard releaseSidecar.wait(timeout: .now() + .seconds(10)) == .success else { throw CancellationError() }
        }
        let imageWriter = XMPStore {
            embedStarted.withLock { $0 = true }
            guard releaseImage.wait(timeout: .now() + .seconds(10)) == .success else { throw CancellationError() }
        }
        try Data([1]).write(to: fixture.photos.appending(path: "A.NEF"))
        let (workspace, capture) = try await fixture.open(metadataWriter: sidecarWriter, embeddingWriter: imageWriter)
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        let tab = try #require(workspace.activeTab)
        let next = try #require(tab.visible.last)
        defer {
            releaseSidecar.signal()
            releaseImage.signal()
            workspace.close(tab)
        }
        workspace.updateMetadata(capture) { $0.caption = "Background caption" }
        workspace.saveMetadata(capture, advance: true)
        #expect(workspace.displayedJobStatus == nil)
        try await waitUntil { sidecarStarted.withLock { $0 } }
        try await waitUntil { workspace.inspectorDraft(for: next)?.isDirty == false }
        #expect(workspace.focusedCapture?.id == next.id)
        #expect(workspace.editableInspectorCapture(next, in: tab) == next)
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        let activityID = try #require(workspace.metadataSaves.acceptedEdits.first?.id)
        try await waitForJobProgress(workspace, [activityID])
        #expect(workspace.displayedJobStatus?.headline == "Saving metadata")

        releaseSidecar.signal()
        try await waitUntil { embedStarted.withLock { $0 } }
        let reader = XMPStore()
        #expect(try await reader.read(capture.sidecar).metadata.caption == "Background caption")
        #expect(try await reader.readEmbedded(capture.raster!.url).caption == nil)
        #expect(workspace.metadataPending.contains(capture.id))
        releaseImage.signal()
        try await flush(workspace)

        #expect(try await reader.readEmbedded(capture.raster!.url).caption == "Background caption")
        #expect(workspace.displayedJobStatus == nil)
        #expect(workspace.metadataPending.isEmpty)
    }

    @Test(arguments: [false, true])
    func readOnlyCheckRecognizesOnlyTheExactPublishedSidecar(replaceSidecar: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originalFolder = fixture.photos
        let movedFolder = fixture.root.appending(path: "Temporarily unavailable")
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: originalFolder, to: movedFolder)
        })
        let (workspace, capture) = try await fixture.open(metadataWriter: writer)
        workspace.preferences.metadataWriteMode = .sidecar
        let originalImage = try Data(contentsOf: capture.primary.url)
        workspace.updateMetadata(capture) { $0.caption = "A caption saved before verification failed" }
        workspace.saveMetadata(capture)
        try await #require(workspace.metadataSaves.write(for: capture.id)).value
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[capture.id])
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        #expect(workspace.sidecarWriteProblem(for: capture)?.contains("Check Result") == true)
        let tab = try #require(workspace.activeTab)
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning == InterruptedSidecarWrite.message)
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == "A.jpg · " + InterruptedSidecarWrite.message)
        try FileManager.default.moveItem(at: movedFolder, to: originalFolder)
        let published = try Data(contentsOf: capture.sidecar)
        if replaceSidecar { try published.write(to: capture.sidecar, options: .atomic) }
        let beforeCheck = try await writer.read(capture.sidecar)

        try await #require(workspace.checkInterruptedSidecar(interrupted)).value

        #expect(try await writer.read(capture.sidecar) == beforeCheck)
        #expect(try Data(contentsOf: capture.primary.url) == originalImage)
        #expect(workspace.drafts[capture.id]?.isDirty == replaceSidecar)
        #expect((workspace.metadataSaves.interruptedSidecars[capture.id] != nil) == replaceSidecar)
        #expect(workspace.marksStore.hasFailedWrite(for: capture.id) == replaceSidecar)
        #expect(beforeCheck.metadata.caption == "A caption saved before verification failed")
    }

    @Test func confirmingInterruptedSidecarOffersOnlyTheUnattemptedJPEG() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = fixture.photos
        try Data([1]).write(to: original.appending(path: "A.NEF"))
        let moved = fixture.root.appending(path: "Offline")
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: original, to: moved)
        })
        let (workspace, photo) = try await fixture.open(metadataWriter: writer)
        let jpeg = try #require(photo.raster).url
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.updateMetadata(photo) { $0.caption = "After interruption" }
        workspace.saveMetadata(photo)
        await workspace.metadataSaves.drainWrites()
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[photo.id])
        #expect(workspace.retryableInspectorWrite(for: photo) == nil)
        try FileManager.default.moveItem(at: moved, to: original)
        let published = try await writer.read(photo.sidecar)
        try await #require(workspace.checkInterruptedSidecar(interrupted)).value
        let verified = try #require(workspace.focusedCapture)
        try #require(workspace.retryableInspectorWrite(for: verified) != nil)
        #expect(try await writer.readEmbedded(jpeg).caption == nil)
        workspace.saveMetadata(verified)
        await workspace.metadataSaves.drainWrites()
        #expect(try await writer.readEmbedded(jpeg).caption == "After interruption")
        #expect(try await writer.read(photo.sidecar) == published)
        #expect(!workspace.marksStore.hasFailedWrite(for: photo.id))
    }

    @Test func verifyingInterruptedCaptionPreservesAnEarlierFailedRating() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = fixture.photos
        let moved = fixture.root.appending(path: "Temporarily unavailable")
        let failRating = OSAllocatedUnfairLock(initialState: true)
        let writer = XMPStore(beforePublish: {
            if failRating.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        }, afterExchange: {
            try? FileManager.default.moveItem(at: folder, to: moved)
        })
        let (workspace, photo) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.select(photo.id)
        try await #require(workspace.rate(4, surfaceMode: .grid)).value
        let entry = workspace.marksStore.entry(for: photo.id)
        let earlier = try #require(entry.failedWrites[photo.sidecar])
        try #require(earlier.fields == [.rating] && !earlier.publicationUncertain)

        failRating.withLock { $0 = false }
        workspace.updateMetadata(photo) { $0.caption = "Checked caption" }
        workspace.saveMetadata(photo)
        await workspace.metadataSaves.drainWrites()
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[photo.id])
        try #require(entry.failedWrites[photo.sidecar]?.publicationUncertain == true)
        try FileManager.default.moveItem(at: moved, to: folder)
        try await #require(workspace.checkInterruptedSidecar(interrupted)).value

        let saved = try await writer.read(photo.sidecar)
        #expect(saved.metadata.caption == "Checked caption" && saved.metadata.rating == nil)
        #expect(workspace.metadataSaves.interruptedSidecars[photo.id] == nil)
        #expect(entry.failedWrites[photo.sidecar] == earlier)
        #expect(workspace.deliveryHandoffBlock(for: photo) != nil)
        #expect(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid) != nil)
    }

    @Test(arguments: [false, true])
    func checkInterruptedSidecarWorksAfterClosingTab(replaceSidecar: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originalFolder = fixture.photos
        try Data([1]).write(to: originalFolder.appending(path: "A.NEF"))
        let movedFolder = fixture.root.appending(path: "Offline")
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: originalFolder, to: movedFolder)
        })
        let (workspace, capture) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        let jpeg = try #require(capture.raster).url
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.updateMetadata(capture) { $0.caption = "Closed-tab recovery" }
        workspace.saveMetadata(capture)
        await workspace.metadataSaves.drainWrites()
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[capture.id])

        workspace.close(tab)
        try #require(workspace.tabs.isEmpty)
        try FileManager.default.moveItem(at: movedFolder, to: originalFolder)
        let published = try Data(contentsOf: capture.sidecar)
        if replaceSidecar { try published.write(to: capture.sidecar, options: .atomic) }
        let beforeCheck = try await writer.read(capture.sidecar)
        let originalJPEG = try Data(contentsOf: jpeg)

        let check = try #require(workspace.checkInterruptedSidecar(interrupted))
        await check.value

        #expect(try await writer.read(capture.sidecar) == beforeCheck)
        #expect(try Data(contentsOf: jpeg) == originalJPEG)
        #expect((workspace.metadataSaves.interruptedSidecars[capture.id] != nil) == replaceSidecar)
        #expect((workspace.metadataSaves.pendingEmbeddings[interrupted.id] != nil) == !replaceSidecar)
        if !replaceSidecar {
            let entry = workspace.marksStore.entry(for: capture.id)
            #expect(entry.failedWrites[capture.sidecar] == nil)
            #expect(entry.failedWrites[jpeg]?.fields == [.common(.caption)])
        }
    }

    @Test func batchInterruptedSidecarCheckSucceedsAfterClosingTab() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let originalFolder = fixture.photos
        let movedFolder = fixture.root.appending(path: "Offline")
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: originalFolder, to: movedFolder)
        })
        let (workspace, first) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        workspace.preferences.metadataWriteMode = .sidecar
        tab.selection = Set(tab.captures.map(\.id))
        let execution = try workspace.startBatchTemplate(CaptionTemplate(caption: "Batch interrupted"))
        await execution.waitForCompletion()
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[first.id])
        try #require(interrupted.batch)
        #expect(workspace.canCheckInterruptedSidecar(forJobID: interrupted.id))

        workspace.close(tab)
        try #require(workspace.tabs.isEmpty)
        #expect(workspace.canCheckInterruptedSidecar(forJobID: interrupted.id))
        try FileManager.default.moveItem(at: movedFolder, to: originalFolder)
        let beforeCheck = try await writer.read(first.sidecar)

        let check = try #require(workspace.checkInterruptedSidecar(interrupted))
        await check.value

        #expect(try await writer.read(first.sidecar) == beforeCheck)
        #expect(workspace.metadataSaves.interruptedSidecars[first.id] == nil)
        #expect(!workspace.marksStore.hasFailedWrite(for: first.id))
    }

    @Test(arguments: ["close", "navigate"])
    func acceptedRetryCompletesAfterNavigatingTabAway(_ action: String) async throws {
        let gate = EmbeddingGate(pauses: 2, failingCalls: [1])
        try await withMetadataFrames(count: 2, paired: true, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, root in
            defer { gate.resumeAll() }
            let photo = frames[0]
            let other = frames[1]
            let jpeg = try #require(photo.raster).url
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            workspace.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) { $0.caption = "Retry after nav" }
            workspace.finishMetadataAutosave(for: photo.id)
            try await gate.wait(for: 1)
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            let current = try #require(tab.byID[photo.id])
            let record = try #require(workspace.retryableInspectorWrite(for: current))

            // Prepare a genuinely separate replacement folder for the navigate case.
            let replacementFolder = root.appending(path: "OtherFolder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: replacementFolder, withIntermediateDirectories: true)
            let replacementImage = replacementFolder.appending(path: "Other.jpg")
            try Fixture.jpeg(red: 0.9).write(to: replacementImage)
            let replacementBytes = try Data(contentsOf: replacementImage)

            // Queue a paused write on another photo, then accept explicit retry on photo, then close or relocate the tab.
            tab.choose(other.id, extending: false, toggling: false)
            _ = try #require(workspace.rate(3, surfaceMode: .grid))
            try await gate.wait(for: 2)
            workspace.retryInspectorWrite(record, for: current, in: tab)

            if action == "close" {
                workspace.close(tab)
                try #require(workspace.tabs.isEmpty)
            } else {
                let replacementScan = try await scanTestCaptures(in: replacementFolder)
                tab.relocateLease(FolderLease(replacementFolder))
                tab.replaceCaptures(replacementScan, complete: true, marks: [:], ratings: [:])
            }
            workspace.setMetadataDraft(nil, for: photo.id)

            gate.resume()
            await workspace.metadataSaves.drainWrites()
            #expect(try await workspace.metadata.readEmbedded(jpeg).caption == "Retry after nav")
            #expect(!workspace.marksStore.hasFailedWrite(for: photo.id))
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            #expect(try Data(contentsOf: replacementImage) == replacementBytes)
            #expect(!FileManager.default.fileExists(atPath: replacementImage.appendingPathExtension("xmp").path))
        }
    }

    @Test func checkInterruptedSidecarSucceedsWhenTabClosesMidVerificationAndRejectsReplacedImage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originalFolder = fixture.photos
        let movedFolder = fixture.root.appending(path: "Offline")
        let verifyGate = EmbeddingGate(pauses: 1)
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: originalFolder, to: movedFolder)
        }, beforeVerify: verifyGate.pause)
        defer { verifyGate.resumeAll() }
        let (workspace, capture) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.updateMetadata(capture) { $0.caption = "Mid-check close" }
        workspace.saveMetadata(capture)
        await workspace.metadataSaves.drainWrites()
        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[capture.id])

        try FileManager.default.moveItem(at: movedFolder, to: originalFolder)
        let check = try #require(workspace.checkInterruptedSidecar(interrupted))
        try await verifyGate.wait(for: 1)
        // Active sidecar check must be visible in Activity job state.
        #expect(workspace.jobStatuses(includingBriefMetadataJobs: true).contains {
            $0.id == interrupted.id && $0.phase == .checking
        })
        // Close the tab while verifyInterruptedSidecar is actively awaiting on disk.
        workspace.close(tab)
        try #require(workspace.tabs.isEmpty)
        verifyGate.resume()
        await check.value

        #expect(workspace.metadataSaves.interruptedSidecars[capture.id] == nil)
        #expect(!workspace.marksStore.hasFailedWrite(for: capture.id))

        // Now verify a replacement image file is rejected without clearing the interrupted sidecar block.
        let fixture2 = try Fixture()
        defer { fixture2.remove() }
        let folder2 = fixture2.photos
        let moved2 = fixture2.root.appending(path: "Offline2")
        let writer2 = XMPStore(beforePublish: {}, afterExchange: {
            try? FileManager.default.moveItem(at: folder2, to: moved2)
        })
        let (ws2, cap2) = try await fixture2.open(metadataWriter: writer2)
        let tab2 = try #require(ws2.activeTab)
        ws2.preferences.metadataWriteMode = .sidecar
        ws2.updateMetadata(cap2) { $0.caption = "Replaced image check" }
        ws2.saveMetadata(cap2)
        await ws2.metadataSaves.drainWrites()
        let interrupted2 = try #require(ws2.metadataSaves.interruptedSidecars[cap2.id])
        ws2.close(tab2)
        try FileManager.default.moveItem(at: moved2, to: folder2)
        try Fixture.jpeg(red: 0.95).write(to: cap2.primary.url, options: .atomic)
        let check2 = try #require(ws2.checkInterruptedSidecar(interrupted2))
        await check2.value
        #expect(ws2.metadataSaves.interruptedSidecars[cap2.id] != nil)
        #expect(ws2.marksStore.hasFailedWrite(for: cap2.id))
    }

    @Test(arguments: [true, false])
    func aLaterDraftSurvivesWithoutMovingFocusOnSaveCompletion(advance: Bool) async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        try #require(tab.visible.map(\.filename) == ["A.jpg", "B.jpg"])
        workspace.updateMetadata(capture) { $0.caption = "Submitted caption" }

        var advancedTo: String?
        let next = tab.visible[1]
        let destination = advance ? next : capture
        workspace.saveMetadata(capture, advance: advance) { advancedTo = $0 }
        #expect(advancedTo == (advance ? next.id : nil))
        #expect(workspace.focusedCapture?.id == destination.id)
        try #require(workspace.metadataPending.contains(capture.id))
        workspace.updateMetadata(capture) { $0.caption = "Newer unsaved caption" }
        try await flush(workspace)

        #expect(workspace.focusedCapture?.id == destination.id)
        #expect(try await workspace.metadata.readEmbedded(capture.primary.url).caption == "Submitted caption")
        #expect(workspace.drafts[capture.id]?.baseline.caption == "Submitted caption")
        #expect(workspace.drafts[capture.id]?.value.caption == "Newer unsaved caption")
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        let (reopened, _) = try await fixture.open()
        reopened.activeTab?.inspect(capture.id)
        reopened.loadFocusedMetadata()
        await reopened.focusedMetadataTask?.value
        #expect(reopened.drafts[capture.id]?.value.caption == "Submitted caption")
        #expect(reopened.drafts[capture.id]?.isDirty == false)
        #expect(reopened.metadataErrors[capture.id] == nil)
    }

    @Test func pausedInspectorTypingSavesTheLatestCaption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Caption" }
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Caption final" }

        #expect(workspace.hasScheduledMetadataAutosave(for: capture))
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        try await waitUntil { !workspace.hasScheduledMetadataAutosave(for: capture) }
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Caption final")
        #expect(workspace.drafts[capture.id]?.isDirty == false)

        let published = try #require(tab.focused)
        #expect(published != capture)
        #expect(published.primary == capture.primary)
        #expect(workspace.editableInspectorCapture(capture, in: tab) == published)
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Final with credit line" }
        try await workspace.flushMetadataAutosaves(for: [capture])
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Final with credit line")
    }

    @Test func pastedCaptionLineEndingsSaveToSidecarAndJPEG() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try await XMPStore().apply(.init(rating: .set(1)), to: fixture.photos.appending(path: "A.jpg.xmp"), expected: .missing)
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG

        let pasted = "القاهرة & 東京\r\nCafe\u{0301}\r서울 📷\nไทย\u{2028}ท้าย"
        let expected = "القاهرة & 東京\nCafe\u{0301}\n서울 📷\nไทย\u{2028}ท้าย"
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = pasted }
        try await workspace.flushMetadataAutosaves(for: [capture])

        let sidecar = try await workspace.metadata.read(capture.sidecar).metadata.caption
        let jpeg = try await workspace.metadata.readEmbedded(capture.primary.url).caption
        #expect(sidecar.map { Array($0.utf8) } == Array(expected.utf8))
        #expect(jpeg.map { Array($0.utf8) } == Array(expected.utf8))
        #expect(workspace.drafts[capture.id]?.isDirty == false)
    }

    @Test func saveAndNextDuringAutosaveKeepsNewTypingOnTheOriginalFrame() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let writer = XMPStore {
            let first = started.withLock { seen in
                defer { seen = true }
                return !seen
            }
            if first, release.wait(timeout: .now() + .seconds(10)) != .success { throw CancellationError() }
        }
        let (workspace, capture) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        let next = try #require(tab.visible.last)
        defer {
            release.signal()
            workspace.close(tab)
        }
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .preview) { $0.caption = "First revision" }
        workspace.finishMetadataAutosave(for: capture.id, in: tab.id)
        try await waitUntil { started.withLock { $0 } }
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .preview) { $0.caption = "Latest revision" }
        var destination: String?
        workspace.saveMetadata(capture, advance: true, surfaceMode: .preview) { destination = $0 }

        #expect(destination == next.id)
        #expect(workspace.focusedCapture?.id == next.id)
        try await waitUntil { workspace.inspectorDraft(for: next)?.isDirty == false }
        #expect(workspace.inspectorDraft(for: next)?.value.caption == nil)
        workspace.updateInspectorMetadata(next, in: tab, surfaceMode: .preview) { $0.caption = "Second photo" }
        #expect(workspace.inspectorDraft(for: next)?.value.caption == "Second photo")
        #expect(workspace.drafts[capture.id]?.value.caption == "Latest revision")
        #expect(workspace.metadataPending.contains(capture.id))
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        #expect(!FileManager.default.fileExists(atPath: next.sidecar.path))

        release.signal()
        try await workspace.flushMetadataAutosaves(for: [capture, next])
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Latest revision")
        #expect(try await workspace.metadata.read(next.sidecar).metadata.caption == "Second photo")
        #expect(workspace.focusedCapture?.id == next.id)
    }

    @Test func navigatingAfterAnOutsideMetadataEditPreservesTheDraftForRetry() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        let next = try #require(tab.visible.last)
        defer { workspace.close(tab) }
        let writer = XMPStore()
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Draft correction" }
        let outside = try await writer.apply(
            XMPPatch(credit: .set("Outside credit")), to: capture.sidecar,
            expected: try await writer.read(capture.sidecar).version
        )
        workspace.select(next.id)
        #expect(workspace.focusedCapture?.id == next.id)
        await #expect(throws: HandoffAdmissionError.self) {
            try await workspace.flushMetadataAutosaves(for: [capture])
        }
        #expect(!workspace.hasScheduledMetadataAutosave(for: capture))
        #expect(workspace.drafts[capture.id]?.value.caption == "Draft correction")
        #expect(workspace.metadataErrors[capture.id] == XMPStoreError.conflict.localizedDescription)
        #expect(try await writer.read(capture.sidecar) == outside)
        #expect(workspace.jobOutcomes.contains { $0.destination == capture.sidecar.path && $0.phase == .needsAttention })

        workspace.select(capture.id)
        let current = try #require(workspace.focusedCapture)
        await workspace.recheckMetadataVersion(current)?.value
        workspace.saveMetadata(current)
        try await flush(workspace)
        let saved = try await writer.read(capture.sidecar)
        #expect(saved.metadata.caption == "Draft correction")
        #expect(saved.metadata.credit == "Outside credit")
    }

    @Test func closingATabFinishesItsQueuedCaption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Caption before close" }
        workspace.close(tab)
        try await workspace.flushMetadataAutosaves(for: [capture])

        #expect(workspace.tabs.isEmpty)
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Caption before close")
    }

    @Test func quitSavesAValidCaptionAndKeepsUnfinishedKeywordsInTheDraft() async throws {
        let fixture = try Fixture(includeNextFrame: true)
        defer { fixture.remove() }
        let (workspace, first) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        let second = try #require(tab.visible.last)
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorKeywords("\"Cambridge, MA", in: first, tab: tab, surfaceMode: .grid)
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.keywordWarning == "Check keyword quotes")
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == "A.jpg · Check keyword quotes")
        workspace.select(second.id)
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(second, in: tab, surfaceMode: .grid) { $0.caption = "Caption before quit" }
        var warnings = [String]()
        let stay = await workspace.prepareToQuit { prompt in
            guard case .unsavedMetadata(let message) = prompt else { return false }
            warnings.append(message)
            return false
        }.value
        #expect(!stay && !workspace.isQuitting)
        #expect(warnings.count == 1 && warnings[0].contains(first.filename))
        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        #expect(try await workspace.metadata.read(second.sidecar).metadata.caption == "Caption before quit")
        #expect(workspace.drafts[first.id]?.invalidKeywordInput == "\"Cambridge, MA")
        workspace.select(first.id)
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorKeywords("\"Cambridge, MA\"", in: first, tab: tab, surfaceMode: .grid)
        let quit = await workspace.prepareToQuit { prompt in
            guard case .unsavedMetadata(let message) = prompt else { return false }
            warnings.append(message)
            return false
        }.value
        #expect(quit && warnings.count == 1)
        #expect(try await workspace.metadata.read(first.sidecar).metadata.keywords == ["Cambridge, MA"])
    }

    @Test func liveDraftConflictsWithAnOutsideSidecarEditUntilRebased() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.updateMetadata(capture) {
            $0.caption = "Local caption"
            $0.iptc[.city] = .text("Local city")
        }
        let original = try #require(workspace.drafts[capture.id]?.snapshot.version)
        try await flush(workspace)

        let writer = XMPStore()
        let external = try await writer.apply(
            XMPPatch(rating: .set(4), caption: .set("Outside caption"), credit: .set("Outside credit"), iptc: [
                .city: .set(.text("Outside city")), .jobIdentifier: .set(.text("Outside job"))
            ]),
            to: capture.sidecar, expected: original, sourceFiles: [capture.primary]
        )
        workspace.saveMetadata(capture)
        try await waitUntil { !workspace.metadataPending.contains(capture.id) }
        #expect(try await writer.read(capture.sidecar) == external)

        let recheck = try #require(workspace.recheckMetadataVersion(capture))
        await recheck.value
        #expect(workspace.metadataErrors[capture.id] == nil)
        #expect(workspace.drafts[capture.id]?.snapshot.version == external.version)
        #expect(workspace.drafts[capture.id]?.value.caption == "Local caption")
        #expect(workspace.drafts[capture.id]?.value.credit == "Outside credit")
        #expect(workspace.drafts[capture.id]?.value.iptc == [
            .city: .text("Local city"), .jobIdentifier: .text("Outside job")
        ])
        #expect(try await writer.read(capture.sidecar) == external)

        let (rebased, rebasedCapture) = try await fixture.open()
        #expect(rebased.drafts[rebasedCapture.id]?.value.caption == "Outside caption")
        #expect(rebased.drafts[rebasedCapture.id]?.value.credit == "Outside credit")
        #expect(rebased.drafts[rebasedCapture.id]?.value.iptc == [
            .city: .text("Outside city"), .jobIdentifier: .text("Outside job")
        ])
        #expect(rebased.drafts[rebasedCapture.id]?.snapshot.version == external.version)
    }

    @Test func keepDraftPreservesTheLastWritableBaselineUntilTheOutsideSidecarIsRepaired() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (initial, unmodified) = try await fixture.open()
        initial.close(try #require(initial.activeTab))

        let store = XMPStore()
        let empty = try await store.read(unmodified.sidecar)
        let initialSnapshot = try await store.apply(
            XMPPatch(rating: .set(2), caption: .set("Initial caption"), credit: .set("Initial credit"),
                     iptc: [.city: .set(.text("Initial city"))]),
            to: unmodified.sidecar, expected: empty.version, sourceFiles: [unmodified.primary]
        )
        let (workspace, capture) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        workspace.updateMetadata(capture) {
            $0.caption = "Local caption"
            $0.iptc[.city] = .text("Local city")
        }
        let originalDraft = try #require(workspace.drafts[capture.id])
        #expect(originalDraft.snapshot == initialSnapshot)
        #expect(originalDraft.isDirty)

        let outside = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmp:Rating="bad rating" photoshop:Credit="Outside credit" photoshop:City="Outside city">
            <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Outside caption</rdf:li></rdf:Alt></dc:description>
          </rdf:Description>
        </rdf:RDF>
        """
        let malformed = Data(outside.utf8)
        try malformed.write(to: capture.sidecar, options: .atomic)
        workspace.refresh()
        try await waitUntil { tab.byID[capture.id] != capture }
        let malformedCapture = try #require(tab.byID[capture.id])

        workspace.saveMetadata(malformedCapture)
        await workspace.metadataSaves.write(for: capture.id)?.value
        #expect(workspace.metadataErrors[capture.id] == XMPStoreError.conflict.localizedDescription)
        let keepDraft = try #require(workspace.recheckMetadataVersion(malformedCapture))
        await keepDraft.value

        let strictError = XMPStoreError.unsupportedProperty("xmp:Rating")
        #expect(workspace.metadataErrors[capture.id] == strictError.localizedDescription)
        #expect(workspace.drafts[capture.id] == originalDraft)
        #expect(!workspace.canWriteMetadata(for: malformedCapture, in: tab))
        #expect(try Data(contentsOf: capture.sidecar) == malformed)

        let repairedBytes = Data(outside.replacingOccurrences(of: "bad rating", with: "3").utf8)
        try repairedBytes.write(to: capture.sidecar, options: .atomic)
        workspace.refresh()
        try await waitUntil { tab.byID[capture.id] != malformedCapture }
        let repairedCapture = try #require(tab.byID[capture.id])
        let repairedSnapshot = try await store.read(capture.sidecar)
        let recheck = try #require(workspace.recheckMetadataVersion(repairedCapture))
        await recheck.value

        let rebased = try #require(workspace.drafts[capture.id])
        #expect(workspace.metadataErrors[capture.id] == nil)
        #expect(workspace.canWriteMetadata(for: repairedCapture, in: tab))
        #expect(rebased.snapshot == repairedSnapshot)
        #expect(rebased.baseline.caption == "Outside caption")
        #expect(rebased.baseline.iptc[.city] == .text("Outside city"))
        #expect(rebased.value.caption == "Local caption")
        #expect(rebased.value.iptc[.city] == .text("Local city"))
        #expect(rebased.value.credit == "Outside credit")
        #expect(rebased.value.rating == 3)
        #expect(rebased.isDirty)
        #expect(try Data(contentsOf: capture.sidecar) == repairedBytes)
    }

    @Test func clearingAnInheritedEditorialFieldStaysClearedAfterReopening() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (initial, unmodified) = try await fixture.open()
        initial.close(try #require(initial.activeTab))
        let store = XMPStore()
        let old = try await store.readJPEG(unmodified.primary)
        _ = try await store.embedJPEG(
            XMPPatch(label: .set("Embedded label"), iptc: [.city: .set(.text("Embedded city"))]),
            in: unmodified.primary, expected: old.version
        )

        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        #expect(workspace.drafts[capture.id]?.value.iptc[.city] == .text("Embedded city"))
        workspace.updateMetadata(capture) {
            $0.iptc[.city] = .text("")
            $0.label = "Desk priority"
        }
        workspace.saveMetadata(capture)
        try await flush(workspace)
        #expect(workspace.reviewLabels[capture.id]?.portable == "Desk priority")

        let (reopened, restoredCapture) = try await fixture.open()
        #expect(try await reopened.metadata.read(restoredCapture.sidecar).metadata.iptc[.city] == .text(""))
        #expect(try await reopened.metadata.readJPEG(restoredCapture.primary).metadata.iptc[.city] == .text("Embedded city"))
        #expect(reopened.drafts[restoredCapture.id]?.value.iptc[.city] == nil)
        reopened.updateMetadata(restoredCapture) { $0.iptc[.city] = .text("") }
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == false)
        reopened.updateMetadata(restoredCapture) { $0.label = "" }
        reopened.saveMetadata(restoredCapture)
        try await flush(reopened)
        let saved = try await reopened.metadata.read(restoredCapture.sidecar)
        #expect(saved.hasExplicitLabel)
        #expect(saved.metadata.label == nil)
        #expect(reopened.reviewLabels[restoredCapture.id]?.portable == "")
    }

    @Test func closedTabStillWarnsAboutIncompleteKeywordsAndQuitAnywayDoesNotWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, photo) = try await fixture.open()
        let tab = try #require(workspace.activeTab)
        let original = try Data(contentsOf: photo.primary.url)
        workspace.updateInspectorKeywords("\"Unfinished", in: photo, tab: tab, surfaceMode: .grid)
        workspace.close(tab)
        try #require(workspace.tabs.isEmpty)
        var warnings = [String]()
        let quit = await workspace.prepareToQuit { prompt in
            guard case .unsavedMetadata(let message) = prompt else { return false }
            warnings.append(message)
            return true
        }.value
        #expect(quit && warnings.count == 1)
        #expect(try Data(contentsOf: photo.primary.url) == original)
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.checkpoint.path))
        let (fresh, current) = try await fixture.open()
        #expect(fresh.drafts[current.id]?.invalidKeywordInput == nil)
    }

    @Test func freshLaunchReadsOutsideEditsAndIgnoresOldDraftsAndJournals() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.updateMetadata(capture) { $0.caption = "Saved caption" }
        workspace.saveMetadata(capture)
        await workspace.metadataSaves.drainWrites()
        let prior = try await workspace.metadata.read(capture.sidecar)
        #expect(prior.metadata.caption == "Saved caption")
        for name in ["MetadataDrafts.json", "MetadataWrites", "BatchUndo"] {
            #expect(!FileManager.default.fileExists(atPath: fixture.support.appending(path: name).path))
        }
        let old = [fixture.checkpoint, fixture.support.appending(path: "MetadataWrites/old.json"),
                   fixture.support.appending(path: "BatchUndo/\(UUID())/manifest.json")]
        let legacy = Data("unreadable legacy metadata".utf8)
        for url in old {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try legacy.write(to: url)
        }
        _ = try await XMPStore().apply(.init(caption: .set("Outside caption")), to: capture.sidecar, expected: prior.version)
        let files = old + [capture.sidecar, capture.primary.url]
        let original = try files.map { try Data(contentsOf: $0) }
        let (fresh, current) = try await fixture.open()
        #expect(fresh.drafts[current.id]?.value.caption == "Outside caption")
        #expect(fresh.drafts[current.id]?.isDirty == false)
        #expect(fresh.metadataSaves.pendingEmbeddings.isEmpty && fresh.metadataSaves.interruptedSidecars.isEmpty)
        #expect(fresh.jobOutcomes.isEmpty && fresh.notice == nil)
        #expect(await fresh.prepareToQuit().value)
        #expect(try files.map { try Data(contentsOf: $0) } == original)
    }

    private func flush(_ workspace: Workspace) async throws {
        if let pending = workspace.flushPendingSaves() { try #require(await pending.value) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test func checkInterruptedSidecarSucceedsWhenOpenTabHasUnrelatedScanError() async throws {
        let fixture = try Fixture()
        defer {
            _ = chmod(fixture.photos.path, 0o755)
            fixture.remove()
        }
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            _ = chmod(fixture.photos.path, 0o000)
        })
        let (workspace, capture) = try await fixture.open(metadataWriter: writer)
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar

        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = "Survived scan error" }
        workspace.saveMetadata(capture, in: tab, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        _ = chmod(fixture.photos.path, 0o755)

        let interrupted = try #require(workspace.metadataSaves.interruptedSidecars[capture.id])
        // Simulate an unrelated scan error on the open tab (making tab.canReviewPhotos == false).
        tab.scanError = "Temporary unrelated scan failure"
        #expect(!tab.canReviewPhotos)
        #expect(workspace.canCheckInterruptedSidecar(forJobID: interrupted.id))

        let check = try #require(workspace.checkInterruptedSidecar(interrupted))
        await check.value
        #expect(workspace.metadataSaves.interruptedSidecars[capture.id] == nil)
        #expect(try await XMPStore().read(capture.sidecar).metadata.caption == "Survived scan error")
    }

    @MainActor
    private struct Fixture {
        let root = testPrivateDirectory
            .appending(path: "frame-review-draft-recovery-\(UUID())", directoryHint: .isDirectory)
        let photos: URL
        let support: URL
        var checkpoint: URL { support.appending(path: "MetadataDrafts.json") }

        init(includeNextFrame: Bool = false) throws {
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            try Self.jpeg(red: 0.3).write(to: photos.appending(path: "A.jpg"))
            if includeNextFrame { try Self.jpeg(red: 0.6).write(to: photos.appending(path: "B.jpg")) }
        }

        func open(metadataWriter: XMPStore = XMPStore(),
                  embeddingWriter: XMPStore = XMPStore(qos: .utility)) async throws -> (Workspace, PhotoCapture) {
            let workspace = testWorkspace(supportDirectory: support, metadataWriter: metadataWriter,
                                      embeddingMetadataWriter: embeddingWriter)
            workspace.transferWorkflow.reservations = [:]
            workspace.addTab(FolderLease(photos))
            let scan = try #require(workspace.activeTab?.scanTask)
            await scan.value
            let capture = try #require(workspace.focusedCapture)
            await workspace.focusedMetadataTask?.value
            try #require(workspace.drafts[capture.id] != nil)
            return (workspace, capture)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        static func jpeg(red: CGFloat) throws -> Data {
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
}
