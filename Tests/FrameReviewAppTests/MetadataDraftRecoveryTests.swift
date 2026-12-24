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

    @Test func joinedCheckpointsKeepTheNewestEditAndRemoveRevertedDrafts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        let clean = try #require(workspace.drafts[capture.id])
        workspace.updateMetadata(capture) { $0.caption = "First edit" }
        let pending = try #require(workspace.flushMetadataDrafts())
        workspace.updateMetadata(capture) { $0.caption = "Newer edit" }
        let joined = try #require(workspace.flushMetadataDrafts())
        #expect(pending == joined)
        try #require(await joined.value)
        let checkpoint = try JSONDecoder().decode([String: MetadataDraft].self, from: Data(contentsOf: fixture.checkpoint))
        #expect(checkpoint[capture.id]?.value.caption == "Newer edit")
        #expect(!workspace.draftStore.hasUncheckpointedChanges)

        workspace.setMetadataDraft(clean, for: capture.id)
        try await flush(workspace)
        let cleared = try JSONDecoder().decode([String: MetadataDraft].self, from: Data(contentsOf: fixture.checkpoint))
        #expect(cleared.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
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
        let issues: [URL: MetadataEmbeddingIssue] = [
            photo.primary.url: .init(message: "Embedding was not attempted.", publicationUncertain: false),
            raw: .init(message: "Check the original before writing again.", publicationUncertain: true)
        ]
        workspace.metadataSaves.embeddingIssues[photo.id] = issues
        let snapshot = InspectorPresentationSnapshot(workspace: workspace, tab: tab)
        let warning = try #require(snapshot.save?.warning)
        #expect(warning.contains("A.ARW") && warning.contains("unconfirmed"))
        #expect(warning.contains("A.jpg · Embedding was not attempted."))
        #expect(!warning.contains("XMP"))
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
        #expect(snapshot.availableDraft != nil)
        #expect(workspace.metadataSaves.embeddingIssues[photo.id] == issues)
        #expect(!workspace.metadataSaves.hasWork)
        #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
    }

    @Test func latestDraftSurvivesQuitAndIsWrittenToXMPOnlyOnSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.updateMetadata(capture) { $0.caption = "Earlier draft" }
        workspace.updateMetadata(capture) {
            $0.caption = "Latest caption\nSecond line"
            $0.headline = "Local headline"
            $0.keywords = ["client", "portrait"]
            $0.iptc[.altText] = .text("Two people talking backstage")
        }

        try await flush(workspace)
        #expect(FileManager.default.fileExists(atPath: fixture.checkpoint.path))
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))

        let (reopened, restoredCapture) = try await fixture.open()
        reopened.preferences.metadataWriteMode = .sidecar
        let draft = try #require(reopened.drafts[restoredCapture.id])
        #expect(draft.value.caption == "Latest caption\nSecond line")
        #expect(draft.value.headline == "Local headline")
        #expect(draft.value.keywords == ["client", "portrait"])
        #expect(draft.value.iptc[.altText] == .text("Two people talking backstage"))
        #expect(draft.isDirty)
        #expect(!FileManager.default.fileExists(atPath: restoredCapture.sidecar.path))

        reopened.saveMetadata(restoredCapture)
        try #require(reopened.metadataPending.contains(restoredCapture.id))
        try await flush(reopened)
        let written = try await reopened.metadata.read(restoredCapture.sidecar)
        #expect(written.metadata.caption == draft.value.caption)
        #expect(written.metadata.headline == draft.value.headline)
        #expect(written.metadata.keywords == draft.value.keywords)
        #expect(written.metadata.iptc == draft.value.iptc)

        let (saved, savedCapture) = try await fixture.open()
        #expect(saved.drafts[savedCapture.id]?.value.caption == draft.value.caption)
        #expect(saved.drafts[savedCapture.id]?.value.iptc == draft.value.iptc)
        #expect(saved.drafts[savedCapture.id]?.isDirty == false)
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

    @Test func idleEditCheckpointsBeforeQuit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.updateMetadata(capture) { $0.caption = "Periodic checkpoint" }

        try await waitUntil { FileManager.default.fileExists(atPath: fixture.checkpoint.path) }
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Periodic checkpoint")
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == true)
        #expect(!FileManager.default.fileExists(atPath: restoredCapture.sidecar.path))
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

    @Test(arguments: ["unchanged", "image changed", "sidecar changed", "unreadable receipt", "embedding fails", "sidecar fallback"])
    func reopeningNeverWritesAnInterruptedJPEGSave(_ state: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        if state != "sidecar fallback" {
            _ = try await XMPStore().apply(.init(rating: .set(1)), to: fixture.photos.appending(path: "A.jpg.xmp"), expected: .missing)
        }
        if state == "sidecar fallback" {
            let jpeg = fixture.photos.appending(path: "A.jpg")
            let original = try Data(contentsOf: jpeg)
            var indexed = Data(original.prefix(2))
            indexed.append(contentsOf: [0xFF, 0xE2, 0x00, 0x06, 0x4D, 0x50, 0x46, 0x00])
            indexed.append(contentsOf: original.dropFirst(2))
            try indexed.write(to: jpeg)
        }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(fixture.photos) where scan.isComplete { captures = scan.captures }
        let capture = try #require(captures.first)
        let writer = XMPStore()
        if state == "sidecar fallback" {
            await #expect(throws: (any Error).self) {
                _ = try await writer.planCaptureWrite(XMPPatch(caption: .set("Recorded caption")), to: capture, policy: .sidecarAndJPEG)
            }
            #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
            return
        }
        let plan = try await writer.planCaptureWrite(XMPPatch(caption: .set("Recorded caption")), to: capture,
                                                     policy: .sidecarAndJPEG)
        let saved = try await writer.applyCaptureSidecar(plan)
        let recordID = UUID()
        let journalFolder = fixture.support.appending(path: "MetadataWrites")
        let journal = MetadataEmbeddingJournal(folder: journalFolder)
        let record = PendingMetadataEmbedding(id: recordID, folder: fixture.photos, captureID: capture.id,
                                              expectedImages: [capture.primary], remaining: saved.projections)
        try journal.save(record)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        #expect(json["lastFailure"] == nil) // Journals from older versions must remain recoverable.
        let log = JobLog(fileURL: fixture.support.appending(path: "Jobs.log"))
        log.record(.init(jobID: recordID, workflow: .saveMetadata, severity: .error, step: "Needs attention",
                         message: "XMP sidecar saved. Embedding stopped before all files were verified."))
        await log.flush()
        if state == "image changed" {
            try Data(contentsOf: capture.primary.url).write(to: capture.primary.url, options: .atomic)
        } else if state == "sidecar changed" {
            _ = try await writer.apply(XMPPatch(caption: .set("External caption")), to: capture.sidecar,
                                       expected: saved.snapshot.version)
        } else if state == "unreadable receipt" {
            try Data("damaged journal record".utf8).write(to: journalFolder.appending(path: "unreadable.json"))
        }
        let originalJPEG = try Data(contentsOf: capture.primary.url)
        let originalXMP = try Data(contentsOf: capture.sidecar)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let imageWriter = XMPStore(beforePublish: {
            attempts.withLock { $0 += 1 }
            if state == "embedding fails" { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let (workspace, opened) = try await fixture.open(embeddingWriter: imageWriter)
        defer { if let tab = workspace.activeTab { workspace.close(tab) } }
        #expect(try Data(contentsOf: capture.sidecar) == originalXMP)
        #expect(opened.id == capture.id)
        #expect(try Data(contentsOf: capture.primary.url) == originalJPEG)
        #expect(try await journal.records(in: fixture.photos).map(\.id) == [recordID])
        #expect(workspace.metadataSaves.pendingEmbeddings[recordID]?.canRetry == false)
        #expect(attempts.withLock { $0 } == 0)
    }

    @Test func reopeningRetainsFailedEmbeddingWithoutResubmission() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try await XMPStore().apply(.init(rating: .set(1)), to: fixture.photos.appending(path: "A.jpg.xmp"), expected: .missing)
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(fixture.photos) where scan.isComplete { captures = scan.captures }
        let capture = try #require(captures.first)
        let writer = XMPStore()
        let plan = try await writer.planCaptureWrite(XMPPatch(caption: .set("Recorded caption")), to: capture,
                                                     policy: .sidecarRAWAndJPEG)
        let sidecar = try await writer.applyCaptureSidecar(plan)
        #expect(sidecar.projections.count == 1)
        let sourceBytes = try Data(contentsOf: capture.primary.url)
        let xmpBytes = try Data(contentsOf: capture.sidecar)
        let recordID = UUID()
        let journal = MetadataEmbeddingJournal(folder: fixture.support.appending(path: "MetadataWrites"))
        try journal.save(PendingMetadataEmbedding(id: recordID, folder: fixture.photos, captureID: capture.id,
                                                   expectedImages: [capture.primary], remaining: sidecar.projections,
                                                   lastFailure: "XMP sidecar saved. The original embedding failed."))
        let (firstOpen, _) = try await fixture.open()
        try await waitUntil { firstOpen.metadataSaves.pendingEmbeddings[recordID] != nil }
        #expect(try Data(contentsOf: capture.primary.url) == sourceBytes)
        let corruptReceipt = fixture.support.appending(path: "MetadataWrites").appending(path: "unreadable.json")
        try Data("damaged journal record".utf8).write(to: corruptReceipt)
        let (workspace, _) = try await fixture.open()
        try await waitUntil { workspace.metadataSaves.pendingEmbeddings[recordID] != nil }
        #expect(try Data(contentsOf: capture.primary.url) == sourceBytes)
        #expect(try await journal.records(in: fixture.photos).map(\.id) == [recordID])
        #expect(workspace.jobOutcomes.contains { $0.destination == corruptReceipt.path && $0.phase == .needsAttention })
        #expect(workspace.metadataSaves.pendingEmbeddings[recordID]?.canRetry == false)
        #expect(try Data(contentsOf: capture.sidecar) == xmpBytes)
        #expect(try Data(contentsOf: capture.primary.url) == sourceBytes)
        #expect(try await journal.records(in: fixture.photos).map(\.id) == [recordID])
        #expect(try Data(contentsOf: corruptReceipt) == Data("damaged journal record".utf8))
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
        #expect(beforeCheck.metadata.caption == "A caption saved before verification failed")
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
        let (reopened, _) = try await fixture.open()
        let restoredCapture = try #require(reopened.activeTab?.byID[capture.id])
        reopened.activeTab?.inspect(capture.id)
        reopened.loadFocusedMetadata()
        await reopened.focusedMetadataTask?.value
        #expect(reopened.drafts[restoredCapture.id]?.baseline.caption == "Submitted caption")
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Newer unsaved caption")
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == true)
        #expect(reopened.metadataErrors[restoredCapture.id] == nil)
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
        try #require(await workspace.prepareToQuit(confirmStop: { true }).value)

        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
        #expect(try await workspace.metadata.read(second.sidecar).metadata.caption == "Caption before quit")
        let reopened = testWorkspace(supportDirectory: fixture.support)
        #expect(reopened.drafts[first.id]?.invalidKeywordInput == "\"Cambridge, MA")
    }

    @Test func restoredDraftConflictsWithAnOutsideSidecarEditUntilRebased() async throws {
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
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(reopened.metadataErrors[restoredCapture.id] == XMPStoreError.conflict.localizedDescription)
        #expect(reopened.drafts[restoredCapture.id]?.snapshot.version == original)
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Local caption")

        reopened.saveMetadata(restoredCapture)
        try await waitUntil { !reopened.metadataPending.contains(restoredCapture.id) }
        #expect(try await writer.read(capture.sidecar) == external)

        let recheck = try #require(reopened.recheckMetadataVersion(restoredCapture))
        await recheck.value
        #expect(reopened.metadataErrors[restoredCapture.id] == nil)
        #expect(reopened.drafts[restoredCapture.id]?.snapshot.version == external.version)
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Local caption")
        #expect(reopened.drafts[restoredCapture.id]?.value.credit == "Outside credit")
        #expect(reopened.drafts[restoredCapture.id]?.value.iptc == [
            .city: .text("Local city"), .jobIdentifier: .text("Outside job")
        ])
        #expect(try await writer.read(capture.sidecar) == external)

        try await flush(reopened)
        let (rebased, rebasedCapture) = try await fixture.open()
        #expect(rebased.metadataErrors[rebasedCapture.id] == nil)
        #expect(rebased.drafts[rebasedCapture.id]?.value.caption == "Local caption")
        #expect(rebased.drafts[rebasedCapture.id]?.value.credit == "Outside credit")
        #expect(rebased.drafts[rebasedCapture.id]?.value.iptc == [
            .city: .text("Local city"), .jobIdentifier: .text("Outside job")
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
        #expect(workspace.portableLabels[capture.id] == "Desk priority")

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
        #expect(reopened.portableLabels[restoredCapture.id] == "")
    }

    @Test func discardingRestoredDraftClearsItsCheckpoint() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.updateMetadata(capture) { $0.caption = "Discard this draft" }
        try await flush(workspace)

        let (reopened, restoredCapture) = try await fixture.open()
        try #require(reopened.drafts[restoredCapture.id]?.isDirty == true)
        reopened.reloadMetadata(restoredCapture)
        await reopened.focusedMetadataTask?.value
        try await flush(reopened)

        let (discarded, discardedCapture) = try await fixture.open()
        #expect(discarded.drafts[discardedCapture.id]?.value.caption == nil)
        #expect(discarded.drafts[discardedCapture.id]?.isDirty == false)
        #expect(!FileManager.default.fileExists(atPath: discardedCapture.sidecar.path))
    }

    @Test func sameNameReplacementKeepsTheOldDraftReadableWithoutApplyingIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.updateMetadata(capture) { $0.caption = "Caption for the original JPEG" }
        try await flush(workspace)

        let replacement = try Fixture.jpeg(red: 0.9)
        try replacement.write(to: capture.primary.url, options: .atomic)
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(restoredCapture.id == capture.id)
        try #require(restoredCapture.primary.revision != capture.primary.revision)
        #expect(reopened.metadataErrors[restoredCapture.id] == XMPStoreError.sourceChanged.localizedDescription)
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Caption for the original JPEG")

        reopened.saveMetadata(restoredCapture)
        try await waitUntil { !reopened.metadataPending.contains(restoredCapture.id) }
        #expect(!FileManager.default.fileExists(atPath: restoredCapture.sidecar.path))
        #expect(try Data(contentsOf: restoredCapture.primary.url) == replacement)
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == true)
    }

    @Test func checkpointFailureBlocksQuitAndLeavesTheDraftAvailableForRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        try FileManager.default.createDirectory(at: fixture.checkpoint, withIntermediateDirectories: false)
        try Data([1]).write(to: fixture.checkpoint.appending(path: "Obstacle"))
        workspace.updateMetadata(capture) { $0.caption = "Save this after the retry" }
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == "A.jpg · Unsaved metadata edits")

        let failed = try #require(workspace.flushPendingSaves())
        #expect(await failed.value == false)
        #expect(workspace.drafts[capture.id]?.value.caption == "Save this after the retry")
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        let tab = try #require(workspace.activeTab)
        let error = try #require(workspace.draftCheckpointError)
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning == error)
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == "A.jpg · " + error)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))

        try FileManager.default.removeItem(at: fixture.checkpoint)
        try await flush(workspace)
        #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning == nil)
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == "A.jpg · Unsaved metadata edits")
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(reopened.drafts[restoredCapture.id]?.value.caption == "Save this after the retry")
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == true)
    }

    @Test func unreadableCheckpointIsPreservedWhileExplicitXMPSaveStillWorks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let corrupt = Data("{ unfinished checkpoint".utf8)
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: false)
        try corrupt.write(to: fixture.checkpoint)

        let (workspace, capture) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        #expect(workspace.notice?.contains("Local caption drafts could not be opened") == true)
        workspace.notice = nil
        workspace.updateMetadata(capture) { $0.caption = "Caption saved to the sidecar" }
        let blocked = try #require(workspace.flushPendingSaves())
        #expect(await blocked.value == false)
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        #expect(!FileManager.default.fileExists(atPath: capture.sidecar.path))
        #expect(try Data(contentsOf: fixture.checkpoint) == corrupt)

        workspace.notice = nil
        workspace.saveMetadata(capture)
        try #require(workspace.metadataPending.contains(capture.id))
        try await flush(workspace)
        #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Caption saved to the sidecar")
        #expect(workspace.drafts[capture.id]?.isDirty == false)
        #expect(try Data(contentsOf: fixture.checkpoint) == corrupt)
    }

    @Test func alreadyVerifiedCaptionClearsAStaleCheckpointOnOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, capture) = try await fixture.open()
        workspace.updateMetadata(capture) { $0.caption = "Caption already published" }
        let original = try #require(workspace.drafts[capture.id]?.snapshot.version)
        try await flush(workspace)

        let writer = XMPStore()
        let published = try await writer.apply(
            XMPPatch(caption: .set("Caption already published"), credit: .set("Outside credit")),
            to: capture.sidecar, expected: original, sourceFiles: [capture.primary]
        )
        let (reopened, restoredCapture) = try await fixture.open()
        #expect(reopened.drafts[restoredCapture.id]?.isDirty == false)
        #expect(reopened.drafts[restoredCapture.id]?.snapshot.version == published.version)
        #expect(reopened.drafts[restoredCapture.id]?.value.credit == "Outside credit")
        #expect(reopened.metadataErrors[restoredCapture.id] == nil)
        #expect(try await writer.read(capture.sidecar) == published)

        try await flush(reopened)
        let recovered = testWorkspace(supportDirectory: fixture.support)
        #expect(recovered.drafts[restoredCapture.id]?.isDirty != true)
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

    @MainActor
    private struct Fixture {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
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
