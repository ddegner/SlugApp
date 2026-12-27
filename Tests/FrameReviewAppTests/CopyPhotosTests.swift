import AppKit
import Dispatch
import Foundation
import FrameReviewCore
import os
import Testing
@testable import FrameReviewApp

@MainActor
struct CopyPhotosTests {
    @Test(arguments: [false, true])
    func dragFollowsTheReviewedTIFFWhenItsGroupingChanges(rawArrives: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tiff = fixture.photos.appending(path: "Frame.tif")
        let raw = fixture.photos.appending(path: "Frame.NEF")
        try fixture.writeSources(["Frame.tif": Data([1]), "Frame.tif.xmp": Data(Self.sidecar.utf8)])
        if !rawArrives { try Data([2]).write(to: raw) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let original = try #require(tab.captures.first { $0.primary.url == tiff })
        let drag = workspace.freezePhotoDrag([original], lease: tab.lease)
        if rawArrives { try Data([2]).write(to: raw) }
        else {
            await workspace.focusedMetadataTask?.value
            let sibling = try #require(tab.captures.first { $0.primary.url == raw })
            workspace.marksStore.setError("RAW read failed.", for: sibling.id)
            try FileManager.default.removeItem(at: raw)
        }
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        let reviewed = try #require(tab.captures.first { $0.primary.url == tiff })
        try #require(original.id != reviewed.id)
        #expect(workspace.marksStore.error(for: reviewed.id) != "RAW read failed.")
        #expect(drag.captures == [reviewed])
        workspace.acceptFileCommand(drag)
        defer { workspace.finishFileCommand(drag) }
        let sent = try await workspace.currentPhotosForPasteboard(drag)
        #expect(sent.flatMap(\.files).map(\.url) == [tiff, original.sidecar])
    }

    @Test(arguments: [false, true])
    func finderDropProtectsTheEditedPhotoAfterConflictChoices(batch: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try jpeg(.green)
        try fixture.writeSources(["Frame.JPG": jpeg, "Frame.JPG.xmp": Data(Self.sidecar.utf8),
                                  "Frame.NEF": Data([1]), "Other.JPG": jpeg])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let frame = try #require(tab.captures.first { $0.filename == "Frame.JPG" })
        let other = try #require(tab.captures.first { $0.filename == "Other.JPG" })
        let raw = try #require(tab.captures.first { $0.filename == "Frame.NEF" })
        let clipboard = EditorialClipboard(sourceName: "Copy.JPG", snapshot: .init(values: XMPMetadata(caption: "Pending"), creators: []))
        let fields: Set<InspectorField> = [.metadata(.caption)]
        if batch {
            tab.selection = [frame.id, other.id]
            workspace.refreshSelectionMetadata(in: .grid)
            workspace.rememberMetadataPasteFields(fields)
            try #require(workspace.stageSelectionMetadataPaste(clipboard))
        } else {
            workspace.editorialPastes[frame.id] = SingleEditorialPaste(tabID: tab.id, capture: frame,
                expectedSidecarVersion: .missing, clipboard: clipboard, fields: fields)
        }
        defer {
            if batch { workspace.discardSelectionMetadataEdits() }
            else { workspace.discardEditorialPaste(for: frame) }
        }
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [frame.sidecar]))
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [PhotoLibrary.resolvedMemberURL(frame.sidecar)]))
        #expect(await !workspace.hasUnfinishedMetadataEditOffMain(removing: [PhotoLibrary.resolvedMemberURL(raw.primary.url)]))
        let output = fixture.root.appending(path: "Copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = workspace.access.authorize(fixture.root)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([frame.sidecar as NSURL]))
        try #require(workspace.receivePhotoDrop(board, into: output, opensFolders: false, move: true))
        let id = try #require(workspace.dropJobStatus?.id)
        await workspace.dropTransferTask?.value
        let operations = try #require(workspace.operations)
        #expect(workspace.jobOutcomes.first { $0.id == id }?.message?.contains("metadata edits") == true)
        #expect(try await operations.job(id: id) == nil)
        #expect(try fixture.contents(of: output).isEmpty)
        #expect(try Data(contentsOf: frame.sidecar) == Data(Self.sidecar.utf8))
        #expect(await !workspace.hasUnfinishedMetadataEditOffMain(removing: [raw.primary.url]))

        // Replace and Keep Both resolve the same conflict to different files.
        let incoming = try frame.files.map { file in
            let url = output.appending(path: file.url.lastPathComponent)
            try Data([7]).write(to: url)
            return url
        }
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.photos))
        let prepared = try await PhotoDropPlan.prepare(.files(incoming), staged: [], move: false,
                                                       destination: fixture.photos, identity: identity)
        let drop = try #require(prepared)
        let preview = try await operations.previewPhotoTransfer(groups: drop.groups, destination: fixture.photos)
        let reserve: @Sendable (FileJob) async throws -> Void = { job in
            try await workspace.reserveDrop(job, for: drop)
        }
        do {
            _ = try await operations.confirmPhotoTransfer(preview, choices: [0: .replace], beforeCommit: reserve)
            Issue.record("Replace accepted files covered by a pending paste.")
        } catch let error as HandoffAdmissionError {
            #expect(error.reason.contains("metadata edits"))
        }
        #expect(try await operations.jobs().isEmpty)
        let copy = try await operations.confirmPhotoTransfer(preview, choices: preview.keepBothChoices, beforeCommit: reserve)
        #expect(copy != nil)
        #expect(workspace.pendingMetadataEdit(matching: { $0 == frame.id }) != nil)
    }

    @Test func droppingPhotoInFolderAIgnoresFailedEditOnSameNamedPhotoInFolderBWhileProtectingExactSidecarAndParentAlias() async throws {
        let root = testPrivateDirectory.appending(path: "same-name-drop-\(UUID())", directoryHint: .isDirectory)
        let folderA = root.appending(path: "A", directoryHint: .isDirectory)
        let folderB = root.appending(path: "B", directoryHint: .isDirectory)
        let aliasA = root.appending(path: "AliasA", directoryHint: .isDirectory)
        let output = root.appending(path: "Output", directoryHint: .isDirectory)
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: aliasA, withDestinationURL: folderA)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageBytes = try jpeg(.green)
        let fileA = folderA.appending(path: "photo.jpg")
        let fileB = folderB.appending(path: "photo.jpg")
        try imageBytes.write(to: fileA)
        try imageBytes.write(to: fileB)
        // Standalone JPEGs own <filename>.xmp (photo.jpg.xmp).
        let sidecarAURL = folderA.appending(path: "photo.jpg.xmp")
        let sidecarBURL = folderB.appending(path: "photo.jpg.xmp")
        try Data(Self.sidecar.utf8).write(to: sidecarAURL)
        try Data(Self.sidecar.utf8).write(to: sidecarBURL)

        let longDebounce = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        let workspace = testWorkspace(supportDirectory: support, metadataClock: longDebounce)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        _ = workspace.access.authorize(root)
        workspace.addTab(FolderLease(folderA))
        await workspace.activeTab?.scanTask?.value
        let tabA = try #require(workspace.activeTab)
        let photoA = try #require(tabA.captures.first)
        try #require(photoA.sidecar == sidecarAURL)
        workspace.addTab(FolderLease(folderB))
        await workspace.activeTab?.scanTask?.value
        let tabB = try #require(workspace.activeTab)
        let photoB = try #require(tabB.captures.first)
        try #require(photoB.sidecar == sidecarBURL)
        defer {
            workspace.close(tabA)
            workspace.close(tabB)
        }

        // 1. Record a failed write AND start a pending autosave via updateInspectorMetadata on B/photo.jpg
        // while A/photo.jpg is clean. Dropping A/photo.jpg must ignore B's failed edit and leave B's pending
        // autosave and sidecar untouched.
        workspace.marksStore.recordRejectedEdit(XMPPatch(rating: .set(4)), for: photoB, policy: .sidecar, reason: "Simulated failure on B")
        workspace.folderTabs.activate(tabB.id)
        tabB.choose(photoB.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(photoB, in: tabB, surfaceMode: .grid) { $0.caption = "Mid-typing on B" }
        try #require(workspace.drafts[photoB.id]?.isDirty == true)
        try #require(workspace.hasScheduledMetadataAutosave(for: photoB))
        let sidecarBBytesBeforeDrop = try Data(contentsOf: photoB.sidecar)

        // Exact alias / sidecar protection: B's draft blocks B's owned sidecar, NOT A/photo.jpg or AliasA/photo.jpg!
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [photoB.sidecar]))
        #expect(await !workspace.hasUnfinishedMetadataEditOffMain(removing: [fileA]))
        #expect(await !workspace.hasUnfinishedMetadataEditOffMain(removing: [aliasA.appending(path: "photo.jpg")]))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([fileA as NSURL]))
        try #require(workspace.receivePhotoDrop(board, into: output, opensFolders: false, move: false))
        await workspace.dropTransferTask?.value
        #expect(FileManager.default.fileExists(atPath: output.appending(path: "photo.jpg").path))
        #expect(workspace.hasScheduledMetadataAutosave(for: photoB))
        #expect(try Data(contentsOf: photoB.sidecar) == sidecarBBytesBeforeDrop)

        // 2. Now switch to tabA (which legitimately flushes B on focus departure), start a REAL pending
        // autosave on A/photo.jpg, and drop A/photo.jpg into a second output folder. Flushing A's real
        // pending autosave ahead of the provisional drop barrier must NEVER deadlock.
        let output2 = root.appending(path: "Output2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output2, withIntermediateDirectories: true)
        workspace.folderTabs.activate(tabA.id)
        tabA.choose(photoA.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        await workspace.metadataSaves.drainWrites()
        let sidecarBBytesBeforeSecondDrop = try Data(contentsOf: photoB.sidecar)
        let refreshedA = try #require(tabA.byID[photoA.id])
        workspace.updateInspectorMetadata(refreshedA, in: tabA, surfaceMode: .grid) { $0.caption = "Pre-barrier flushed A" }
        try #require(workspace.hasScheduledMetadataAutosave(for: refreshedA))
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [refreshedA.sidecar]))
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [aliasA.appending(path: "photo.jpg")]))
        #expect(await workspace.hasUnfinishedMetadataEditOffMain(removing: [aliasA.appending(path: refreshedA.sidecar.lastPathComponent)]))

        let board2 = NSPasteboard.withUniqueName()
        defer { board2.releaseGlobally() }
        try #require(board2.writeObjects([fileA as NSURL]))
        try #require(workspace.receivePhotoDrop(board2, into: output2, opensFolders: false, move: false))
        await workspace.dropTransferTask?.value
        #expect(FileManager.default.fileExists(atPath: output2.appending(path: "photo.jpg").path))
        #expect(!workspace.hasScheduledMetadataAutosave(for: refreshedA))
        #expect(try await workspace.metadata.read(refreshedA.sidecar).metadata.caption == "Pre-barrier flushed A")
        #expect(try Data(contentsOf: photoB.sidecar) == sidecarBBytesBeforeSecondDrop)
    }

    @Test(arguments: [(false, "After copy"), (true, "After copy"), (true, "")])
    func provisionalDropFreezesOnlyPreExistingTypingAndSeparatesSynchronousPostDropEdits(
        _ hasEarlierTyping: Bool, _ replacement: String
    ) async throws {
        let root = testPrivateDirectory.appending(path: "drop-ordering-\(UUID())", directoryHint: .isDirectory)
        let folderA = root.appending(path: "A", directoryHint: .isDirectory)
        let folderB = root.appending(path: "B", directoryHint: .isDirectory)
        let output = root.appending(path: "Output", directoryHint: .isDirectory)
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageBytes = try jpeg(.green)
        let fileA = folderA.appending(path: "photo.jpg")
        let fileB = folderB.appending(path: "photo.jpg")
        try imageBytes.write(to: fileA)
        try imageBytes.write(to: fileB)

        let longDebounce = ReviewDebounceClock { _ in try await Task.sleep(for: .seconds(60)) }
        let workspace = testWorkspace(supportDirectory: support, metadataClock: longDebounce)
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.refreshHistory()
        await workspace.historyTask?.value
        _ = workspace.access.authorize(root)

        workspace.addTab(FolderLease(folderA))
        await workspace.activeTab?.scanTask?.value
        let tabA = try #require(workspace.activeTab)
        let photoA = try #require(tabA.captures.first)

        workspace.addTab(FolderLease(folderB))
        await workspace.activeTab?.scanTask?.value
        let tabB = try #require(workspace.activeTab)
        let photoB = try #require(tabB.captures.first)
        defer {
            workspace.close(tabA)
            workspace.close(tabB)
        }

        // Active B, B focused and loaded.
        workspace.folderTabs.activate(tabB.id)
        tabB.choose(photoB.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value

        if hasEarlierTyping {
            workspace.updateInspectorMetadata(photoB, in: tabB, surfaceMode: .grid) { $0.caption = "Before copy" }
            try #require(workspace.hasScheduledMetadataAutosave(for: photoB))
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([fileB as NSURL]))

        // Edit or clear the caption before the asynchronous drop can resolve its targets.
        try #require(workspace.receivePhotoDrop(board, into: output, opensFolders: false, move: false))
        let laterCaption = replacement.isEmpty ? nil : replacement
        workspace.updateInspectorMetadata(photoB, in: tabB, surfaceMode: .grid) { $0.caption = laterCaption }
        if laterCaption != nil { try #require(workspace.hasScheduledMetadataAutosave(for: photoB)) }

        await workspace.dropTransferTask?.value

        let copied = output.appending(path: "photo.jpg")
        try #require(FileManager.default.fileExists(atPath: copied.path))
        let copiedEmbedded = try await workspace.metadata.readEmbedded(copied)
        let expectedCopiedCaption: String? = hasEarlierTyping ? "Before copy" : nil
        #expect(copiedEmbedded.caption == expectedCopiedCaption)

        // Post-drop typing must still be pending on B (never promoted ahead of the copy barrier) and A untouched.
        let currentB = try #require(tabB.byID[photoB.id])
        #expect(workspace.hasScheduledMetadataAutosave(for: currentB))
        #expect(workspace.drafts[photoB.id]?.value.caption == laterCaption)
        #expect(try Data(contentsOf: fileA) == imageBytes)
        #expect(!FileManager.default.fileExists(atPath: photoA.sidecar.path))

        // The later edit belongs only to the source.
        workspace.finishMetadataAutosave(for: photoB.id)
        await workspace.metadataSaves.drainWrites()
        #expect(!workspace.hasScheduledMetadataAutosave(for: try #require(tabB.byID[photoB.id])))

        let sourceEmbedded = try await workspace.metadata.readEmbedded(fileB)
        #expect((sourceEmbedded.caption ?? "") == replacement)
        #expect(try await workspace.metadata.readEmbedded(copied).caption == expectedCopiedCaption)

        // Undo must revert just the later edit.
        let undo = workspace.reviewCommandAction(.undoReview, surfaceMode: .grid)
        try #require(undo.isEnabled)
        undo.perform()
        await workspace.reviewUndoTask?.value
        #expect(try await workspace.metadata.readEmbedded(fileB).caption == expectedCopiedCaption)
    }

    @Test(arguments: [false, true])
    func auditFinderDropRespectsPendingSidecarForIndependentImage(_ hasSibling: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = Data(Self.sidecar.utf8)
        try fixture.writeSources(["Frame.JPG": try jpeg(.green), "Frame.JPG.xmp": bytes])
        if hasSibling { try fixture.writeSources(["Frame.ARW": Data([1])]) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let photo = try #require(tab.captures.first { $0.filename == "Frame.JPG" })
        try #require(!photo.hasAmbiguousCompanions && photo.usesFilenameID == hasSibling)
        try #require(photo.sidecar.lastPathComponent == "Frame.JPG.xmp")
        let destination = fixture.root.appending(path: "Copies", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let output = destination.appending(path: "Frame.JPG.xmp")
        _ = workspace.access.authorize(fixture.root)
        let target = ReviewTab(lease: FolderLease(destination))
        workspace.folderTabs.append(target)
        defer { workspace.close(target) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([photo.sidecar as NSURL]))
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let updated = Data(Self.sidecar.replacingOccurrences(of: "Source caption", with: "Corrected caption").utf8)
        let save = workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: [photo]) { _ in
            for await _ in stream { break }
            do { try updated.write(to: photo.sidecar, options: .atomic) } catch { Issue.record(error) }
        }
        try #require(workspace.reservedMetadataPhotoIDs.contains(photo.id))
        let blocked = workspace.newTransferPlanBlock(for: [photo.sidecar])
        #expect(blocked != nil)
        try #require(workspace.receivePhotoDrop(board, into: destination, opensFolders: false, move: false))
        let copying = try #require(workspace.dropTransferTask)
        try #require(workspace.reservedMetadataPhotoIDs.contains(photo.id))
        #expect(!FileManager.default.fileExists(atPath: output.path))
        gate.finish()
        await save.value
        await copying.value
        #expect(try Data(contentsOf: output) == updated)
        #expect(workspace.newTransferPlanBlock(for: [photo.sidecar]) == nil)
        #expect(try Data(contentsOf: photo.sidecar) == updated)
    }

    @Test(arguments: [ReviewMode.grid, .preview, .compare, .survey], [1, 2])
    func copyAndPrintKeepTheApprovedPhotosAcrossCommandDismissal(_ mode: ReviewMode, candidate: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["A.JPG": try jpeg(.green), "B.JPG": try jpeg(.blue), "C.JPG": try jpeg(.red)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.presentPrintLayout = {}
        let frames = tab.visible
        tab.mode = mode
        if mode == .compare { tab.reference = frames[0].id }
        if mode == .survey {
            let marks = Dictionary(uniqueKeysWithValues: frames.map { ($0.id, LocalMark(picked: true)) })
            tab.refreshSurvey(marks: marks, ratings: [:], labels: [:])
            tab.survey.focus = frames[candidate].id
            tab.survey.isInspecting = true
        }
        tab.selection = [frames[0].id, frames[1].id]
        tab.focus = frames[candidate].id
        let expected = mode == .grid ? Array(frames.prefix(2)) : [frames[candidate]]
        let copy = workspace.reviewCommandAction(.copyPhotos, surfaceMode: mode)
        let print = workspace.reviewCommandAction(.printPhotos, surfaceMode: mode)
        try #require(copy.isEnabled && print.isEnabled)
        #expect(tab.selection == [frames[0].id, frames[1].id])
        tab.selection = [frames[2].id]
        tab.inspect(frames[candidate == 1 ? 2 : 1].id, in: mode)
        print.perform()
        copy.perform()
        #expect(workspace.copyDraft?.source === tab.lease)
        #expect(workspace.copyDraft?.copyCaptures == expected)
        #expect(workspace.printLayout.selection?.lease === tab.lease)
        #expect(workspace.printLayout.selection?.photos.map(\.filename) == expected.map(\.filename))
        workspace.printLayout.close()
    }

    @Test func printFollowsVerifiedEditsAndRenamesButRejectsAnExternalReplacement() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Approved.JPG": try jpeg(.green)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.presentPrintLayout = {}
        workspace.selectAll()
        let original = try #require(tab.visible.first)
        let save = try #require(workspace.rate(4, surfaceMode: .grid))
        workspace.printPhotosAction(in: .grid).perform()
        let layout = workspace.printLayout
        defer { layout.close() }
        let selection = try #require(layout.selection)
        await layout.prepare(selection, in: workspace)
        await save.value
        let saved = try #require(tab.byID[original.id])
        try #require(saved.primary != original.primary)
        #expect(selection.photos.first?.file == saved.primary)
        #expect(layout.errorMessage == nil && layout.sources.first?.pixels != nil)

        let rename = try #require(workspace.renamePhotoInline(saved, stem: "Renamed", in: tab))
        await rename.value
        await workspace.transferTask?.value
        await tab.scanTask?.value
        let renamed = try #require(tab.visible.first)
        try #require(renamed.filename == "Renamed.JPG")
        #expect(selection.photos.first?.filename == "Approved.JPG")
        #expect(selection.photos.first?.file == renamed.primary)

        try jpeg(.red).write(to: renamed.primary.url, options: .atomic)
        layout.begin(selection)
        await layout.prepare(selection, in: workspace)
        #expect(layout.errorMessage != nil && !layout.isReading && !layout.canPrint)
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
    }

    @Test func clipboardIncludesTheFirstVerifiedSidecarEvenIfSelectionChangesDuringSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["First.JPG": try jpeg(.green), "Second.JPG": try jpeg(.blue)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let first = try #require(tab.visible.first)
        let second = try #require(tab.visible.last)
        workspace.select(first.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Before Copy" }
        try #require(workspace.drafts[first.id]?.isDirty == true)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let task = try #require(workspace.copyToClipboard([first], board: board))
        workspace.select(second.id, surfaceMode: .grid)
        try #require(await task.value, "Clipboard handoff failed. \(workspace.notice ?? "")")
        let urls = try #require(board.readObjects(forClasses: [NSURL.self]) as? [URL])
        #expect(urls == [first.primary.url, first.sidecar])
        #expect(board.string(forType: .string) == first.filename)
        #expect(try await workspace.metadata.read(first.sidecar).metadata.caption == "Before Copy")
    }

    @Test func copyWaitsForTheFirstSidecarAndDeliversTheLastCaption() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try jpeg(.green)
        try fixture.writeSources(["First.JPG": original, "Second.JPG": try jpeg(.blue)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let first = try #require(tab.visible.first)
        let second = try #require(tab.visible.last)
        workspace.select(first.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        let caption = "Last correction before sending"
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = caption }
        try #require(workspace.drafts[first.id]?.isDirty == true)
        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))

        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = draft.copyOptions
        options.embedSavedXMP = true
        workspace.setCopyPhotoOptions(options, for: draft)
        let plan = try #require(workspace.previewTransfer(draft))
        workspace.select(second.id, surfaceMode: .grid)
        await plan.value
        let preview = try #require(draft.copyPreview)
        #expect(Set(preview.items.map { $0.destination.lastPathComponent }) == ["First.JPG", "First.JPG.xmp"])
        let jpegURL = try #require(preview.items.first { $0.embedsMetadata }?.destination)
        let xmpURL = try #require(preview.items.first { $0.destination.pathExtension == "xmp" }?.destination)

        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try await workspace.metadata.read(xmpURL).metadata.caption == caption)
        #expect(try await workspace.metadata.readEmbedded(jpegURL).caption == caption)
        #expect(try Data(contentsOf: first.primary.url) == original)
    }

    @Test func stoppingCopyWhileWaitingForMetadataLeavesTheSaveAndReviewIntact() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": try jpeg(.green)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let frame = try #require(tab.visible.first)
        workspace.select(frame.id, surfaceMode: .grid)
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        try await #require(workspace.previewTransfer(draft)).value
        let plan = try #require(draft.copyPreview)

        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        var saveFinished = false
        let save = workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: [frame]) { _ in
            for await _ in stream { break }
            saveFinished = !Task.isCancelled
        }
        let commit = try #require(workspace.commitTransfer(draft))
        await Task.yield()
        #expect(draft.waitingForCopyMetadata)
        workspace.stopTransfer()
        gate.finish()
        await save.value
        await commit.value

        #expect(saveFinished)
        #expect(!draft.committing && !draft.waitingForCopyMetadata)
        #expect(draft.copyPreview != nil && draft.error == nil)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func copyRequiresARevisedPlanWhenMetadataChangesAfterReview() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": try jpeg(.green)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let frame = try #require(tab.visible.first)
        workspace.select(frame.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        try await #require(workspace.previewTransfer(draft)).value
        let oldPlan = try #require(draft.copyPreview)

        workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.caption = "New caption after review" }
        try #require(workspace.drafts[frame.id]?.isDirty == true)
        try await #require(workspace.commitTransfer(draft)).value
        #expect(!FileManager.default.fileExists(atPath: oldPlan.destination.path))
        #expect(draft.copyPreview == nil)
        #expect(draft.error == "Metadata changed.")
        #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "New caption after review")

        try await #require(workspace.previewTransfer(draft)).value
        let updatedPlan = try #require(draft.copyPreview)
        #expect(updatedPlan.items.contains { $0.destination.pathExtension == "xmp" })
    }

    @Test func copyKeepsTheCaptionWhenTheSidecarWasChangedOutsideTheApp() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": try jpeg(.green)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let frame = try #require(tab.visible.first)
        workspace.select(frame.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        let caption = "Caption awaiting conflict recovery"
        workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.caption = caption }
        try #require(workspace.drafts[frame.id]?.isDirty == true)
        let externallyAddedSidecar = Data(Self.sidecar.utf8)
        try externallyAddedSidecar.write(to: frame.sidecar, options: .atomic)

        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        try await #require(workspace.previewTransfer(draft)).value
        #expect(draft.copyPreview == nil)
        #expect(draft.error?.contains("Frame.JPG") == true)
        #expect(draft.error?.contains(XMPStoreError.conflict.localizedDescription) == true)
        #expect(workspace.drafts[frame.id]?.value.caption == caption)
        #expect(try Data(contentsOf: frame.sidecar) == externallyAddedSidecar)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func failedJPEGWriteBlocksOnlyCopiesThatNeedTheJPEG() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = Data("RAW original".utf8), original = try jpeg(.green)
        try fixture.writeSources(["Frame.ARW": raw, "Frame.JPG": original])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        let pair = try #require(tab.visible.first)
        let companion = try #require(pair.raster)
        workspace.selectAll()
        await workspace.focusedMetadataTask?.value
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: pair.id, files: [(companion.url, .failed)])
        let failures = workspace.marksStore.unresolvedFiles
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = .jpegOnly
        try await #require(workspace.previewTransfer(draft)).value
        #expect(draft.copyPreview == nil && draft.error?.contains(pair.filename) == true)

        draft.copyOptions.components = .rawOnly
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(try fixture.contents(of: preview.destination) == ["Frame.ARW": raw])
        #expect(try Data(contentsOf: companion.url) == original)
        #expect(workspace.marksStore.unresolvedFiles == failures)
    }

    @Test(arguments: [false, true])
    func jpegOnlyDeliveryUsesTheSettingUnlessTheCopyOptsOut(optOut: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try jpeg(.green)
        try fixture.writeSources(["Frame.ARW": Data("RAW".utf8), "Frame.JPG": original,
                                  "Frame.xmp": Data(Self.sidecar.utf8)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .default
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = draft.copyOptions
        options.components = .jpegOnly
        // Explicit legacy delivery options still support the metadata write policy.
        options.embedSavedXMP = optOut ? false : nil
        workspace.setCopyPhotoOptions(options, for: draft)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        let jpegItem = try #require(preview.items.first { $0.destination.pathExtension.lowercased() == "jpg" })
        #expect(jpegItem.embedsMetadata == !optOut)
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        if optOut {
            #expect(try Data(contentsOf: jpegItem.destination) == original)
        } else {
            let saved = try await workspace.metadata.readEmbedded(jpegItem.destination)
            #expect(saved.caption == "Source caption" && saved.rating == 4)
        }
        #expect(try Data(contentsOf: fixture.photos.appending(path: "Frame.JPG")) == original)
    }

    @Test func stoppedIngestReleasesItsReservationSoAFreshCopyCanVerifyAndDeliverThePair() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let rawBytes = Data("original RAW".utf8)
        let jpegBytes = try jpeg(.green)
        try fixture.writeSources(["Frame.ARW": rawBytes, "Frame.JPG": jpegBytes])
        let raw = fixture.photos.appending(path: "Frame.ARW")
        let sourceJPEG = fixture.photos.appending(path: "Frame.JPG")
        let output = fixture.root.appending(path: "Ingested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)

        let stopsIngest = OSAllocatedUnfairLock(initialState: true)
        let (workspace, _) = try await fixture.open { item, checkpoint in
            if stopsIngest.withLock({ $0 }), item.source.pathExtension == "JPG", case .beforePublish = checkpoint {
                throw FileOperationError.journal("Stop before publishing the JPEG companion")
            }
        }
        defer { workspace.tabs.forEach(workspace.close) }
        let operations = try #require(workspace.operations)
        let ingest = try await operations.previewIngest(groups: [IngestGroup(files: [raw, sourceJPEG])], primary: output)
        let planned = try await operations.confirmIngest(ingest)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.run(jobID: planned.id)
        }
        stopsIngest.withLock { $0 = false }
        let stopped = try #require(try await operations.job(id: planned.id))
        let outputRAW = output.appending(path: "Frame.ARW")
        let outputJPEG = output.appending(path: "Frame.JPG")
        #expect(stopped.kind == .copy)
        #expect(!stopped.isPhotoCopy)
        try #require(stopped.completedCount == 1 && !stopped.isComplete)
        #expect(try Data(contentsOf: outputRAW) == rawBytes)
        #expect(!FileManager.default.fileExists(atPath: outputJPEG.path))
        let canonicalOutput = output.resolvingSymlinksInPath()
        let priorIdentity = try fileIdentity(outputRAW)
        workspace.refreshHistory()
        await workspace.historyTask?.value
        #expect(workspace.transferReservations?[stopped.id] == nil)
        let outputs = try await scanTestCaptures(in: output)
        let split = try #require(outputs.first)
        #expect(workspace.transferBlock(for: split)?.contains("Ingest") == true)
        #expect(workspace.executionHandoffBlock(for: split) != nil)

        workspace.selectAll()
        try #require(workspace.canHandoff)
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(CopyPhotoOptions(destination: .chooseEachTime), for: draft)
        draft.primary = FolderLease(output)
        try await #require(workspace.previewTransfer(draft)).value
        let copy = try #require(draft.copyPreview)
        try #require(copy.nameConflicts.isEmpty && copy.alreadyPresentFileCount == 1)
        try #require(Set(copy.items.map(\.destination.path)) == [
            canonicalOutput.appending(path: "Frame.ARW").path,
            canonicalOutput.appending(path: "Frame.JPG").path
        ])

        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        let fresh = try #require(workspace.currentJob)
        #expect(fresh.id != stopped.id && fresh.isComplete && fresh.isPhotoCopy)
        #expect(try await operations.job(id: stopped.id)?.completedCount == 1)
        #expect(try fileIdentity(outputRAW) == priorIdentity)
        #expect(try Data(contentsOf: outputJPEG) == jpegBytes)
        #expect(try Data(contentsOf: raw) == rawBytes)
        #expect(try Data(contentsOf: sourceJPEG) == jpegBytes)
    }

    @Test func copyKeepsItsOriginalBatchWhileReviewSelectionChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["First.JPG": Data([1]), "Second.JPG": Data([2])]
        try fixture.writeSources(originals)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        let first = try #require(tab.visible.first)
        let second = try #require(tab.visible.last)
        workspace.select(first.id, surfaceMode: .grid)
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        #expect(!workspace.hasReviewModal)
        draft.copyOptions.completion = .none

        workspace.select(second.id, surfaceMode: .grid)
        workspace.beginCopyPhotos()
        #expect(workspace.dialog === draft)
        #expect(workspace.currentSelection == [second])
        #expect(draft.copyCaptures == [first])

        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        #expect(preview.items.map(\.source.lastPathComponent) == ["First.JPG"])
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.dialog == nil)
        #expect(try fixture.contents(of: preview.destination) == ["First.JPG": Data([1])])
        #expect(workspace.currentSelection == [second])
        let jobID = try #require(workspace.currentJob?.id)
        #expect(workspace.displayedJobStatus?.id == jobID)
        #expect(workspace.displayedJobStatus?.phase == .done)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: jobID))
        #expect(Set(log.entries.map(\.step)).isSuperset(of: ["Start", "Done"]))
        #expect(log.entries.allSatisfy { $0.workflow == .copyPhotos })
    }

    @Test(arguments: ["dirty", "laterSave", "pending", "history", "reservation", "policy", "destination"])
    func copyHonorsItsAcceptedPolicyAndRejectsConflictingWrites(_ change: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": try jpeg(.green)])
        let holderSource = fixture.root.appending(path: "Journal Gate.JPG")
        let holderDestination = fixture.root.appending(path: "Journal Gate Output", directoryHint: .isDirectory)
        try Data("independent photo".utf8).write(to: holderSource)
        try FileManager.default.createDirectory(at: holderDestination, withIntermediateDirectories: false)
        let holderEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseHolder = DispatchSemaphore(value: 0)
        let (workspace, tab) = try await fixture.open { item, checkpoint in
            guard item.source.lastPathComponent == "Journal Gate.JPG", case .beforePublish = checkpoint else { return }
            holderEntered.withLock { $0 = true }
            guard releaseHolder.wait(timeout: .now() + .seconds(15)) == .success else {
                throw FileOperationError.journal("The Copy admission test did not release the journal gate.")
            }
        }
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        workspace.select(capture.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        let operations = try #require(workspace.operations)
        let holder = try await operations.planCopy(groups: [[holderSource]], primary: holderDestination)
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Proofs", embedSavedXMP: true), for: draft)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)

        let holding = Task { try await operations.run(jobID: holder.id) }
        defer { releaseHolder.signal() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !holderEntered.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(holderEntered.withLock { $0 })
        let commit = try #require(workspace.commitTransfer(draft))
        await Task.yield()
        let error: String
        switch change {
        case "policy":
            workspace.preferences.metadataWriteMode = workspace.preferences.metadataWriteMode == .sidecar ? .sidecarAndJPEG : .sidecar
            error = ""
        case "destination":
            draft.copyOptions.subfolderPattern = "Different"
            error = "Copy settings changed"
        case "dirty", "laterSave":
            workspace.updateMetadata(capture) { $0.caption = "A new caption draft" }
            try #require(workspace.drafts[capture.id]?.isDirty == true)
            if change == "laterSave" {
                workspace.preferences.metadataWriteMode = .sidecar
                workspace.saveMetadata(capture)
                #expect(workspace.metadataSaves.hasAdmission(for: capture.id))
            }
            error = ""
        case "pending":
            workspace.marksStore.beginWrite(capture.id)
            error = "Wait for the metadata save for Frame.JPG"
        case "history":
            workspace.transferWorkflow.reservations = nil
            error = "Checking transfer history."
        default:
            let output = try #require(preview.items.first?.destination)
            workspace.transferWorkflow.reservations?[UUID()] = TransferReservation(
                captureIDs: [CopyDestinations.captureID(for: output)], kind: .rename
            )
            error = "incomplete rename"
        }
        releaseHolder.signal()
        try #require(try await holding.value.isComplete)
        await commit.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        if error.isEmpty {
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.currentJob?.isComplete == true)
            #expect(try Data(contentsOf: preview.destination.appending(path: "Frame.JPG")) == Data(contentsOf: capture.primary.url))
            #expect(!FileManager.default.fileExists(atPath: preview.destination.appending(path: "Frame.JPG.xmp").path))
            if change == "dirty" { #expect(workspace.drafts[capture.id]?.isDirty == true) }
            if change == "laterSave" {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "A new caption draft")
            }
            return
        }
        #expect(workspace.dialog === draft)
        #expect(draft.error?.contains(error) == true)
        #expect(try await operations.jobs().map(\.id) == [holder.id])
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))
        workspace.marksStore.endWrite(capture.id)
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test(arguments: [true, false])
    func plainCopyCarriesCurrentSidecarsAndIgnoresPreferencesThatCannotChangeBytes(embeddingEnabled: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.ARW": Data([1]), "Frame.xmp": Data(Self.sidecar.utf8)])
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.embedSavedXMP = embeddingEnabled
        let edited = Data("Camera Raw edits".utf8)
        for name in ["Frame.xmp", "Frame.acr"] {
            try edited.write(to: fixture.photos.appending(path: name), options: .atomic)
        }
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        for name in ["Frame.xmp", "Frame.acr"] {
            #expect(try Data(contentsOf: preview.destination.appending(path: name)) == edited)
        }
        #expect(try Data(contentsOf: preview.destination.appending(path: "Frame.ARW")) == Data([1]))
    }

    @Test(arguments: [true, false])
    func copyRejectsChangesToTheFrozenFiles(validateAtStart: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["Frame.JPG": Data([1]), "Frame.xmp": Data(Self.sidecar.utf8)]
        try fixture.writeSources(originals)
        let (workspace, _) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)

        if validateAtStart { try await #require(workspace.previewTransfer(draft)).value }
        let name = validateAtStart ? "Frame.xmp" : "Frame.JPG"
        let changed = fixture.photos.appending(path: name)
        try Data(contentsOf: changed).write(to: changed, options: .atomic)
        if validateAtStart { try await #require(workspace.commitTransfer(draft)).value }
        else { try await #require(workspace.previewTransfer(draft)).value }

        #expect(workspace.dialog === draft)
        #expect(draft.error?.contains("reopen Copy Photos") == true)
        #expect(workspace.transferTask == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.photos.appending(path: "Edit").path))
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    @Test(arguments: [CopyPhotoComponents.both, .jpegOnly, .developedOnly])
    func aLateAdjustmentUsesTheSameComponentChoiceAsAnExistingOne(_ component: CopyPhotoComponents) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try jpeg(.green)
        let adjustments = Data("Camera Raw edits".utf8)
        try fixture.writeSources(["Early.JPG": image, "Early.acr": adjustments, "Late.JPG": image])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = component
        draft.copyOptions.completion = .none
        try adjustments.write(to: fixture.photos.appending(path: "Late.acr"))
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        var expected = ["Early.JPG": image, "Late.JPG": image]
        if component == .both {
            expected["Early.acr"] = adjustments
            expected["Late.acr"] = adjustments
        }
        #expect(Set(preview.items.map(\.source.lastPathComponent)) == Set(expected.keys))
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(try fixture.contents(of: preview.destination) == expected)
    }

    @Test func rawCopyIgnoresChangesToTheOmittedJPEGAtPlanningAndConfirmation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let expected = ["Frame.ARW": Data([1]), "Frame.xmp": Data(Self.sidecar.utf8)]
        try fixture.writeSources(expected)
        let omitted = fixture.photos.appending(path: "Frame.JPG")
        try jpeg(.green).write(to: omitted)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = .rawOnly
        draft.copyOptions.completion = .none
        try jpeg(.red).write(to: omitted, options: .atomic)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        try jpeg(.blue).write(to: omitted, options: .atomic)
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(try fixture.contents(of: preview.destination) == expected)
    }

    @Test func embeddingOneJPEGDoesNotAddMetadataInputsToAPlainCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plain = try jpeg(.green)
        try fixture.writeSources(["Plain.JPG": plain, "Plain.ARW": Data([1]), "Editorial.JPG": try jpeg(.blue),
                                  "Editorial.JPG.xmp": Data(Self.sidecar.utf8)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = .jpegOnly
        draft.copyOptions.embedSavedXMP = true
        draft.copyOptions.completion = .none
        let omitted = fixture.photos.appending(path: "Plain.ARW")
        let pair = try #require(tab.visible.first { $0.isPair })
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: pair.id, files: [(pair.primary.url, .failed)])
        try Data([2]).write(to: omitted, options: .atomic)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        #expect(preview.items.filter(\.embedsMetadata).map(\.source.lastPathComponent) == ["Editorial.JPG"])
        try Data([3]).write(to: omitted, options: .atomic)
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(try Data(contentsOf: preview.destination.appending(path: "Plain.JPG")) == plain)
        let image = preview.destination.appending(path: "Editorial.JPG")
        #expect(try await workspace.metadata.readEmbedded(image).caption == "Source caption")
    }

    @Test func savedJPEGEmbeddingUsesASidecarArrivingBeforePlanning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Editorial.JPG": try jpeg(.blue)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = .jpegOnly
        draft.copyOptions.embedSavedXMP = true
        draft.copyOptions.completion = .none
        let original = try #require(draft.copyCaptures.first)
        try Data(Self.sidecar.utf8).write(to: original.sidecar)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        #expect(preview.items.filter(\.embedsMetadata).map(\.source.lastPathComponent) == ["Editorial.JPG"])
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        let image = preview.destination.appending(path: "Editorial.JPG")
        #expect(try await workspace.metadata.readEmbedded(image).caption == "Source caption")
    }

    @Test(arguments: CopyPhotoComponents.allCases)
    func oneActionCopiesOnlyMatchingImagesAndUnchangedCompanions(_ component: CopyPhotoComponents) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals: [String: Data] = [
            "Alone.JPG": try jpeg(.red), "OnlyRaw.ARW": Data([1]),
            "Pair.ARW": Data([2]), "Pair.jpg": try jpeg(.blue), "Pair.xmp": Data(Self.sidecar.utf8),
            "Pair.acr": Data([3]), "Single.heic": Data([4]),
            "Sony.ARW": Data([5]), "Sony.HIF": Data([6]), "Sony.xmp": Data(Self.sidecar.utf8)
        ]
        try fixture.writeSources(originals)
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.saved.copyPhotoOptions = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "{date}_{slug}",
            filenamePattern: "Old_{sequence}", components: component, embedSavedXMP: true,
            applyTemplate: true, captionTemplateID: UUID(), completion: .open, collision: .unique
        )
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        #expect(draft.copyOptions.filenamePattern.isEmpty && !draft.copyOptions.applyTemplate)
        #expect(draft.copyOptions.embedSavedXMP == false && draft.copyOptions.collision == .review)
        let name = try draft.folderName(for: draft.copyOptions)
        #expect(name.count == 15 && name.hasSuffix("_Photos"))
        let target = fixture.photos.appending(path: name)
        try await #require(workspace.submitPhotoTransfer(draft)).value
        await workspace.transferCommitTask?.value
        await workspace.transferTask?.value

        let expected: Set<String> = switch component {
        case .both: Set(originals.keys)
        case .rawOnly: ["OnlyRaw.ARW", "Pair.ARW", "Pair.xmp", "Pair.acr", "Sony.ARW", "Sony.xmp"]
        case .developedOnly: ["Alone.JPG", "Pair.jpg", "Pair.xmp", "Single.heic", "Sony.HIF", "Sony.xmp"]
        case .jpegOnly: ["Alone.JPG", "Pair.jpg", "Pair.xmp"]
        }
        #expect(workspace.dialog == nil)
        #expect(workspace.currentJob?.id == draft.id)
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == draft.id)
        #expect(workspace.tabs.count == 2)
        #expect(workspace.tabs.contains { $0.lease.url.path == target.standardizedFileURL.path })
        #expect(workspace.activeTab?.lease.url.resolvingSymlinksInPath().path == fixture.photos.resolvingSymlinksInPath().path)
        #expect(try fixture.contents(of: target) == originals.filter { expected.contains($0.key) })
        for (file, bytes) in originals { #expect(try Data(contentsOf: fixture.photos.appending(path: file)) == bytes) }
    }

    @Test func oneCollisionFailsTheWholeFilteredCopyWithoutOfferingToSkip() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["A.ARW": Data([1]), "B.JPG": Data([2]), "C.JPG": Data([3])])
        let target = fixture.photos.appending(path: "Edit")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([0]).write(to: target.appending(path: "B.JPG"))
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        draft.copyOptions.components = .jpegOnly
        var sounds = 0
        workspace.reviewActivity.failureSound = { sounds += 1 }
        try await #require(workspace.submitPhotoTransfer(draft)).value
        #expect(workspace.copyDraft == nil)
        #expect(workspace.transferCommitTask == nil && workspace.transferTask == nil)
        #expect(try fixture.contents(of: target) == ["B.JPG": Data([0])])
        #expect(sounds == 1)
        #expect(workspace.displayedJobStatus?.phase == .failed)
        let failedPath = try #require(workspace.displayedJobStatus?.destination)
        #expect(URL(filePath: failedPath).resolvingSymlinksInPath() == target.appending(path: "B.JPG").resolvingSymlinksInPath())
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: draft.id, errorsOnly: true))
        #expect(log.entries.map(\.step) == ["Failed"])
    }

    @Test func invalidTypedParentCannotReuseTheLastValidCopyDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["A.JPG": Data([1])])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let saved = draft.copyOptions
        draft.copyParentPath = "Relative/Output"
        workspace.setCopyParent(draft.copyParentPath, for: draft)
        #expect(!draft.qualifies && draft.error != nil)
        #expect(draft.copyParentPath == "Relative/Output")
        #expect(workspace.submitPhotoTransfer(draft) == nil)
        #expect(draft.copyOptions == saved && draft.review == nil)
        workspace.setCopyParent(nil, for: draft)
        #expect(draft.qualifies && draft.error == nil && draft.enteredCopyPath == nil)
        #expect(draft.copyDestinationRoot === tab.lease)
        workspace.cancelTransferDraft(draft)
    }

    @Test func destinationTemplatesRestoreAuthorizedParentsAndCanFollowTheCurrentFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["A.JPG": Data([1])])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        #expect(draft.copyOptions.completion == .open)
        let parent = fixture.root.appending(path: "Output")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        _ = workspace.access.authorize(parent)
        workspace.setCopyParent(parent.path, for: draft)
        draft.copyParentPath = parent.standardizedFileURL.path
        #expect(draft.enteredCopyPath == nil && draft.qualifies)
        draft.copyParentPath = parent.appending(path: "Other").path
        #expect(!draft.qualifies)
        workspace.setCopyParent(parent.path, for: draft)
        draft.copyOptions.subfolderPattern = "{slug}_Picks"
        workspace.saveDestinationTemplate(draft)
        draft.copyOptions.completion = .none
        workspace.saveDestinationTemplate(draft)
        await workspace.writeTask?.value
        let (reopened, second) = try await fixture.open()
        defer { reopened.close(second) }
        #expect(reopened.saved.copyPhotoPresets?.count == 1)
        let saved = try #require(reopened.saved.copyPhotoPresets?.first)
        reopened.selectAll()
        reopened.beginCopyPhotos()
        let next = try #require(reopened.copyDraft)
        reopened.loadCopyPhotoPreset(saved, in: next)
        #expect(next.copyDestinationRoot?.url.path == parent.standardizedFileURL.path)
        #expect(next.copyOptions.completion == .none)
        #expect(try next.folderName(for: next.copyOptions) == "Photos_Picks")
        reopened.setCopyParent(nil, for: next)
        #expect(next.copyDestinationRoot === second.lease)
        next.copyOptions.components = .rawOnly
        #expect(next.copyIssue == "No RAW files selected.")
        #expect(!FileManager.default.fileExists(atPath: parent.appending(path: "Photos_Picks").path))
    }

    @Test func firstCopyOffersEditSubfolderAndCanOpenTheVerifiedDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = Data("prepared photo".utf8)
        try fixture.writeSources(["Frame.JPG": bytes])
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        #expect(draft.copyOptions.destination == .sourceSubfolder)
        #expect(draft.copyOptions.subfolderPattern == "Edit")
        var options = draft.copyOptions
        options.completion = .open
        workspace.setCopyPhotoOptions(options, for: draft)

        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        #expect(preview.destination.lastPathComponent == "Edit")
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.tabs.contains { $0.lease.url.resolvingSymlinksInPath().path == preview.destination.path })
        #expect(workspace.activeTab?.lease.url.resolvingSymlinksInPath().path == fixture.photos.resolvingSymlinksInPath().path)
        #expect(try Data(contentsOf: preview.destination.appending(path: "Frame.JPG")) == bytes)
    }

    @Test(.enabled(if: geteuid() != 0))
    func readOnlySourceRequestsADestinationForSavedOptionsAndPresets() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = try jpeg(.green)
        try fixture.writeSources(["Frame.JPG": bytes])
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.photos.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.photos.path) }

        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let recipe = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Selects",
                                      filenamePattern: "{original}_edit")
        workspace.saved.copyPhotoOptions = recipe
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        #expect(!draft.canCopyToSource)
        #expect(draft.copyOptions.destination == .chooseEachTime)
        #expect(draft.copyOptions.subfolderPattern == "Selects")
        #expect(draft.copyOptions.filenamePattern.isEmpty)
        #expect(!draft.qualifies)

        var preset = recipe
        preset.destination = .sourceFolder
        workspace.loadCopyPhotoPreset(CopyPhotoPreset(name: "Same folder", options: preset), in: draft)
        #expect(draft.copyOptions.destination == .chooseEachTime)
        #expect(draft.copyOptions.subfolderPattern == "Edit")
        #expect(!draft.qualifies)

        draft.primary = FolderLease(fixture.root)
        try await #require(workspace.previewTransfer(draft)).value
        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try Data(contentsOf: fixture.root.appending(path: "Edit/Frame.JPG")) == bytes)
        #expect(try fixture.contents(of: fixture.photos) == ["Frame.JPG": bytes])
    }

    @Test func resolvingOneConflictKeepsReviewAsTheNextCopyPolicy() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sourceBytes = Data("prepared source".utf8)
        let existingBytes = Data("existing destination".utf8)
        try fixture.writeSources(["Frame.JPG": sourceBytes])
        let editFolder = fixture.photos.appending(path: "Edit", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: editFolder, withIntermediateDirectories: false)
        let existing = editFolder.appending(path: "Frame.JPG")
        try existingBytes.write(to: existing)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        var template = CaptionTemplate()
        template.editTemplateText("Frame {sequence}", for: .caption)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = draft.copyOptions
        options.applyTemplate = true
        options.sequenceStart = 37
        options.completion = .none
        workspace.setCopyPhotoOptions(options, for: draft)

        try await #require(workspace.previewTransfer(draft)).value
        #expect(draft.copyPreview?.nameConflicts.count == 1)
        #expect(workspace.commitTransfer(draft) == nil)

        var unique = options
        unique.collision = .unique
        workspace.setCopyPhotoOptions(unique, for: draft)
        try await #require(workspace.previewTransfer(draft)).value
        let revised = try #require(draft.copyPreview)
        let copy = try #require(revised.items.first?.destination)
        #expect(revised.nameConflicts.isEmpty)
        #expect(copy.lastPathComponent != existing.lastPathComponent)
        #expect(!FileManager.default.fileExists(atPath: copy.path))

        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(try Data(contentsOf: copy) == sourceBytes)
        #expect(try Data(contentsOf: existing) == existingBytes)
        let sidecar = copy.appendingPathExtension("xmp")
        #expect(try await workspace.metadata.read(sidecar).metadata.caption == "Frame 0037")
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let next = try #require(workspace.copyDraft)
        #expect(next.copyOptions.collision == .review)
        #expect(!next.copyOptions.applyTemplate)
        // Recreate the explicitly templated job to exercise the original journal's retry behavior.
        workspace.setCopyPhotoOptions(options, for: next)
        try await #require(workspace.previewTransfer(next)).value
        let repeated = try #require(next.copyPreview)
        #expect(repeated.nameConflicts.isEmpty)
        #expect(repeated.alreadyPresentFileCount == 2)
        #expect(repeated.items.first?.destination == copy)

        try Data("edited alternate".utf8).write(to: copy)
        try await #require(workspace.previewTransfer(next)).value
        #expect(next.copyPreview?.nameConflicts.count == 1)
        workspace.cancelTransferDraft(next)
    }

    @Test func ingestOnlyVariablesAreRejectedByBothTemplateEntryPoints() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": Data("photo".utf8)])
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.close(tab) }
        var template = CaptionTemplate()
        template.editTemplateText("{ingestdate} {iseq}", for: .headline)
        template.editTemplateText("Portable", for: .caption)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        workspace.selectAll()
        let issue = try #require(workspace.copyMetadataCompatibilityIssue(for: .init(applyTemplate: true)))
        #expect(issue.contains("{ingestdate}") && issue.contains("{ingestsequence}"))
        do {
            _ = try await workspace.prepareBatchTemplate(template)
            Issue.record("Batch accepted an Ingest-only template")
        } catch {
            #expect(error.localizedDescription == issue)
        }

        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = draft.copyOptions
        options.applyTemplate = true
        workspace.setCopyPhotoOptions(options, for: draft)
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(draft.error == issue)
        workspace.cancelTransferDraft(draft)
        template.setApplied(false, for: .common(.headline))
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        #expect(workspace.copyMetadataCompatibilityIssue(for: options) == nil)
        #expect(try await workspace.prepareBatchTemplate(template).targets.count == 1)
    }

    @Test func rememberedCopyDestinationNeedsReconnectIfItsAuthorizedChildIsMissingOrAFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.JPG": Data("original frame".utf8)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let folder = fixture.root.appending(path: "Remembered Output", directoryHint: .isDirectory)
        _ = workspace.access.authorize(fixture.root)
        let options = CopyPhotoOptions(destination: .chosenFolder, chosenFolderPath: folder.path)
        workspace.saved.copyPhotoOptions = options
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)

        #expect(draft.copyNeedsDestinationReconnect)
        #expect(draft.copyOptions.chosenFolderPath == folder.path)
        #expect(!draft.qualifies)
        #expect(workspace.previewTransfer(draft) == nil)

        let leaf = URL(filePath: folder.path)
        try Data("not a directory".utf8).write(to: leaf)
        workspace.setCopyPhotoOptions(options, for: draft)
        #expect(draft.copyNeedsDestinationReconnect)
        #expect(draft.primary == nil)

        try FileManager.default.removeItem(at: leaf)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var edited = options
        edited.filenamePattern = "Copy_{original}"
        workspace.setCopyPhotoOptions(edited, for: draft)
        #expect(draft.copyNeedsDestinationReconnect)
        #expect(draft.primary == nil)

        workspace.loadCopyPhotoPreset(CopyPhotoPreset(name: "Remembered", options: edited), in: draft)
        #expect(draft.primary?.url.path == folder.standardizedFileURL.path)
        #expect(!draft.copyNeedsDestinationReconnect)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        #expect(draft.copyPreview?.destination.path == folder.resolvingSymlinksInPath().appending(path: "Edit").path)
    }

    @Test func aFreshCopyAfterRelaunchRecognizesRetainedFilesFromTheFailedBatch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["First.JPG": try jpeg(.red), "Second.JPG": try jpeg(.green), "Third.JPG": try jpeg(.blue)]
        try fixture.writeSources(originals)
        let output = fixture.photos.appending(path: "Edit", directoryHint: .isDirectory)
        let firstOutput = output.appending(path: "First.JPG")
        let stoppedJob: UUID

        do {
            let (workspace, tab) = try await fixture.open { item, checkpoint in
                if item.source.lastPathComponent == "Second.JPG", case .afterPublish = checkpoint {
                    throw FileOperationError.journal("Injected failure after publishing the second photo")
                }
            }
            defer { workspace.close(tab) }
            workspace.selectAll()
            workspace.beginCopyPhotos()
            let first = try #require(workspace.copyDraft)
            try await #require(workspace.previewTransfer(first)).value
            try await #require(workspace.commitTransfer(first)).value
            await workspace.transferTask?.value
            await workspace.historyTask?.value
            if let save = workspace.flushPendingSaves() { #expect(await save.value) }

            let operations = try #require(workspace.operations)
            let job = try #require(try await operations.jobs().first)
            stoppedJob = job.id
            #expect(!job.isComplete)
            #expect(!job.wasReversed)
            #expect(job.completedCount == 1)
            #expect(try Data(contentsOf: firstOutput) == originals["First.JPG"])
            #expect(try Data(contentsOf: output.appending(path: "Second.JPG")) == originals["Second.JPG"])
            #expect(!FileManager.default.fileExists(atPath: output.appending(path: "Third.JPG").path))
            #expect(workspace.reviewUndoHistory.next(.undo) != nil)
        }

        let (reopened, tab) = try await fixture.open()
        defer { reopened.close(tab) }
        let operations = try #require(reopened.operations)
        let previous = try #require(try await operations.job(id: stoppedJob))
        #expect(!previous.isComplete)
        reopened.selectAll()
        reopened.beginCopyPhotos()
        let repeatCopy = try #require(reopened.copyDraft)
        #expect(Set(repeatCopy.copyCaptures.map(\.filename)) == Set(originals.keys))
        try await #require(reopened.previewTransfer(repeatCopy)).value
        let preview = try #require(repeatCopy.copyPreview)
        #expect(preview.nameConflicts.isEmpty)
        #expect(preview.alreadyPresentFileCount == 2)

        try await #require(reopened.commitTransfer(repeatCopy)).value
        await reopened.transferTask?.value
        await reopened.historyTask?.value
        let latest = try #require(reopened.currentJob)
        #expect(latest.isComplete)
        #expect(latest.id != stoppedJob)
        #expect(try visibleFiles(in: output) == originals)
        for (name, bytes) in originals {
            #expect(try Data(contentsOf: fixture.photos.appending(path: name)) == bytes)
        }
    }

    @Test func failedCopyKeepsExternalEditsAndAllOriginals() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["First.JPG": try jpeg(.red), "Second.JPG": try jpeg(.green)]
        try fixture.writeSources(originals)
        let external = Data("later change".utf8)
        let (workspace, tab) = try await fixture.open { item, checkpoint in
            guard item.group == 1, case .afterPublish = checkpoint else { return }
            try external.write(to: item.destination)
            throw CocoaError(.fileWriteUnknown)
        }
        defer { workspace.close(tab) }
        var sounds = 0
        workspace.reviewActivity.failureSound = { sounds += 1 }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        try await #require(workspace.submitPhotoTransfer(draft)).value
        await workspace.transferTask?.value
        let failed = try #require(workspace.currentJob)
        let output = fixture.photos.appending(path: "Edit", directoryHint: .isDirectory)
        #expect(!failed.isComplete)
        #expect(sounds == 1)
        #expect(try fixture.contents(of: output) == ["First.JPG": try #require(originals["First.JPG"]), "Second.JPG": external])
        for (name, data) in originals {
            #expect(try Data(contentsOf: fixture.photos.appending(path: name)) == data)
        }
        let operations = try #require(workspace.operations)
        _ = try await operations.recoverPhotoBatches()
        #expect(try fixture.contents(of: output) == ["First.JPG": try #require(originals["First.JPG"]), "Second.JPG": external])
    }

    @Test func matchingCopiesWithNoTransferHistoryLeaveAllExistingFilesInPlace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["First.JPG": try jpeg(.red), "Second.JPG": try jpeg(.blue)]
        try fixture.writeSources(originals)
        let output = fixture.photos.appending(path: "Edit", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        for (name, bytes) in originals { try bytes.write(to: output.appending(path: name)) }
        let originalIDs = try originals.keys.map { try fileIdentity(output.appending(path: $0)) }
        let publicationCount = OSAllocatedUnfairLock(initialState: 0)
        let (workspace, tab) = try await fixture.open { _, checkpoint in
            if case .beforePublish = checkpoint { publicationCount.withLock { $0 += 1 } }
        }
        defer { workspace.close(tab) }
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)

        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        try await #require(workspace.previewTransfer(draft)).value
        let preview = try #require(draft.copyPreview)
        #expect(preview.nameConflicts.isEmpty)
        #expect(preview.alreadyPresentFileCount == originals.count)
        let allPresent = preview.items.allSatisfy(\.isAlreadyPresent)
        #expect(allPresent)

        try await #require(workspace.commitTransfer(draft)).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(publicationCount.withLock { $0 } == 0)
        #expect(try originals.keys.map { try fileIdentity(output.appending(path: $0)) } == originalIDs)
        #expect(try visibleFiles(in: output) == originals)
    }

    @Test func startingCopyOverUsesTheAuthorizedDestinationAndCreatesANewJob() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = Data("original frame".utf8)
        try fixture.writeSources(["Frame.JPG": bytes])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        let folder = fixture.root.appending(path: "Authorized Output", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let authorized = workspace.access.authorize(folder)
        let operations = try #require(workspace.operations)
        let source = fixture.photos.appending(path: "Frame.JPG")
        let preview = try await operations.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [source])], destination: folder, subfolder: nil, conflicts: .fail
        )
        let job = try await operations.confirmPhotoCopy(preview, after: .open)

        #expect(try await workspace.readTransferRecovery(jobID: job.id)?.job.id == job.id)
        #expect(workspace.transferTask == nil)
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        workspace.setCopyPhotoOptions(.init(destination: .chosenFolder, chosenFolderPath: folder.path, completion: .open), for: draft)
        await (try #require(workspace.previewTransfer(draft))).value
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value

        #expect(workspace.activeTab === tab)
        let output = try #require(workspace.tabs.first { $0.id != tab.id })
        #expect(output.lease.url.resolvingSymlinksInPath() == authorized.url.resolvingSymlinksInPath())
        #expect(output.id != tab.id)
        #expect(workspace.currentJob?.isComplete == true)
        #expect(workspace.currentJob?.id != job.id)
        #expect(try await operations.job(id: job.id)?.isComplete == false)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try fixture.contents(of: folder) == ["Frame.JPG": bytes])
        #expect(workspace.access.recent.first?.path == authorized.url.path)
    }

    @Test func copiesOnlyVisibleSelectedJPEGCompanionsAndOpensVerifiedOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals: [String: Data] = [
            "Pair.ARW": Data("camera raw".utf8),
            "Pair.JPG": Data("paired JPEG".utf8),
            "Pair.xmp": Data(Self.sidecar.utf8),
            "Pair.acr": Data("raw adjustments".utf8),
            "Pair.WAV": Data("attached audio".utf8),
            "Hidden.JPG": Data("filtered JPEG".utf8)
        ]
        try fixture.writeSources(originals)
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.tabs.forEach(workspace.close) }
        let destinationRoot = fixture.root.appending(path: "Chosen Output", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destinationRoot, withIntermediateDirectories: false)
        _ = workspace.access.authorize(destinationRoot)
        workspace.selectAll()
        tab.filenameQuery = "Pair"
        workspace.changeFilters()
        #expect(tab.selection.count == 1)
        #expect(workspace.currentSelection.map(\.filename) == ["Pair.ARW"])

        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(
            destination: .chosenFolder, chosenFolderPath: destinationRoot.path, subfolderPattern: "{slug}",
            filenamePattern: "{original}_{sequence}",
            slug: "Delivery", sequenceStart: 7, sequenceDigits: 3,
            components: .jpegOnly, includeAudio: false, completion: .open
        )
        workspace.setCopyPhotoOptions(options, for: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.copyPreview)
        let destination = destinationRoot.resolvingSymlinksInPath().appending(path: "Delivery", directoryHint: .isDirectory)
        #expect(preview.destination.path == destination.path)
        #expect(Set(preview.items.map { $0.source.lastPathComponent }) == ["Pair.JPG", "Pair.xmp"])
        #expect(Set(preview.items.map { $0.destination.lastPathComponent }) == ["Pair_007.JPG", "Pair_007.xmp"])
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        let preparing = try #require(workspace.commitTransfer(draft))
        await preparing.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        #expect(workspace.activeTab === tab)
        let outputTab = try #require(workspace.tabs.first { $0.id != tab.id })
        workspace.activate(outputTab)
        await outputTab.scanTask?.value
        #expect(outputTab.id != tab.id)
        #expect(outputTab.lease.url.path == destination.path)
        #expect(outputTab.captures.map(\.filename) == ["Pair_007.JPG"])
        #expect(tab.selection.count == 1)

        let jobID = try #require(workspace.currentJob?.id)
        let operations = try #require(workspace.operations)
        let ledger = try #require(try await operations.job(id: jobID))
        #expect(ledger.isComplete)
        #expect(ledger.items.count == 2)
        #expect(ledger.items.allSatisfy { $0.verifiedSHA256 != nil })
        let jpeg = try #require(originals["Pair.JPG"])
        let sidecar = try #require(originals["Pair.xmp"])
        #expect(try fixture.contents(of: destination) == [
            "Pair_007.JPG": jpeg,
            "Pair_007.xmp": sidecar
        ])
        #expect(try fixture.contents(of: fixture.photos) == originals)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }

        let reopened = testWorkspace(supportDirectory: fixture.support)
        #expect(reopened.saved.copyPhotoOptions == options)
    }

    @Test func cancelingAReviewedSubfolderCopyCreatesNoFolderOrJournalEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sources = ["Frame.JPG": Data("original frame".utf8)]
        try fixture.writeSources(sources)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Proofs")
        workspace.setCopyPhotoOptions(options, for: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.copyPreview)
        #expect(preview.items.map { $0.destination.lastPathComponent } == ["Frame.JPG"])
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))

        workspace.cancelTransferDraft(draft)
        #expect(workspace.dialog == nil)
        #expect(workspace.commitTransfer(draft) == nil)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(workspace.transferTask == nil)
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))
        #expect(try fixture.contents(of: fixture.photos) == sources)
    }

    @Test func stoppedPreflightCannotClearTheRestartedRequest() async throws {
        let draft = CopyDraft()
        let firstGate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let secondGate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var firstStarts = firstGate.stream.makeAsyncIterator()
        var secondStarts = secondGate.stream.makeAsyncIterator()

        let first = draft.preparePreview { request in
            await withCheckedContinuation { firstGate.continuation.yield($0) }
            #expect(!draft.isCurrentPreview(request))
            throw CocoaError(.fileReadNoSuchFile)
        }
        let releaseFirst = try #require(await firstStarts.next())
        #expect(draft.preparing)
        draft.cancelPreview()
        #expect(!draft.preparing)

        let second = draft.preparePreview { request in
            await withCheckedContinuation { secondGate.continuation.yield($0) }
            #expect(draft.isCurrentPreview(request))
        }
        let releaseSecond = try #require(await secondStarts.next())
        releaseFirst.resume()
        await first.value
        #expect(first.isCancelled)
        #expect(draft.preparing)
        #expect(draft.error == nil)

        releaseSecond.resume()
        await second.value
        #expect(!draft.preparing)
    }

    @Test func stoppingCopyPreflightKeepsOptionsAndChecksTheNewDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = Data("original frame".utf8)
        try fixture.writeSources(["Frame.JPG": bytes])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let original = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Proofs")
        workspace.setCopyPhotoOptions(original, for: draft)
        let stopped = try #require(workspace.previewTransfer(draft))
        #expect(draft.preparing)
        draft.cancelPreview()
        #expect(draft.copyOptions == original)
        #expect(draft.qualifies)
        #expect(draft.copyPreview == nil)

        workspace.setCopyPhotoOptions(
            CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Delivery"), for: draft
        )
        let restarted = try #require(workspace.previewTransfer(draft))
        await stopped.value
        await restarted.value

        let preview = try #require(draft.copyPreview)
        #expect(preview.destination.lastPathComponent == "Delivery")
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Frame.JPG"])
        #expect(!draft.preparing)
        #expect(draft.error == nil)
        #expect(try fixture.contents(of: fixture.photos) == ["Frame.JPG": bytes])
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func quitWaitsForAcceptedCopyCommitAndLeavesItsUnfinishedRecordInLog() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.setColor(.green, atX: 0, y: 0)
        let sourceBytes = try #require(image.representation(using: .jpeg, properties: [:]))
        try fixture.writeSources(["Frame.JPG": sourceBytes])
        let holderSource = fixture.root.appending(path: "Journal Gate.JPG")
        let holderDestination = fixture.root.appending(path: "Journal Gate Output", directoryHint: .isDirectory)
        try Data("independent photo".utf8).write(to: holderSource)
        try FileManager.default.createDirectory(at: holderDestination, withIntermediateDirectories: false)
        let holderEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseHolder = DispatchSemaphore(value: 0)
        let (workspace, tab) = try await fixture.open { item, checkpoint in
            guard item.source.lastPathComponent == "Journal Gate.JPG", case .beforePublish = checkpoint else { return }
            holderEntered.withLock { $0 = true }
            guard releaseHolder.wait(timeout: .now() + .seconds(15)) == .success else {
                throw FileOperationError.journal("The quit test did not release the journal gate.")
            }
        }
        defer { workspace.close(tab) }
        await workspace.focusedMetadataTask?.value
        let operations = try #require(workspace.operations)
        let holder = try await operations.planCopy(groups: [[holderSource]], primary: holderDestination)

        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Recoverable Copy")
        workspace.setCopyPhotoOptions(options, for: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.copyPreview)
        let published = try #require(preview.items.first?.destination)

        let holding = Task { try await operations.run(jobID: holder.id) }
        defer { releaseHolder.signal() }
        let holdingDeadline = ContinuousClock.now + .seconds(5)
        while !holderEntered.withLock({ $0 }), ContinuousClock.now < holdingDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(holderEntered.withLock { $0 })

        _ = try #require(workspace.commitTransfer(draft))
        var stopConfirmed = false
        let quit = workspace.prepareToQuit { prompt in
            #expect(prompt == .stopTransfer(isRename: false))
            stopConfirmed = true
            return true
        }
        var quitResult: Bool?
        let observation = Task { quitResult = await quit.value }
        let confirmationDeadline = ContinuousClock.now + .seconds(5)
        while !stopConfirmed, ContinuousClock.now < confirmationDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(stopConfirmed)
        #expect(workspace.transferCommitTask != nil)
        #expect(workspace.transferTask == nil)
        #expect(quitResult == nil)
        #expect(!FileManager.default.fileExists(atPath: published.path))

        releaseHolder.signal()
        await observation.value
        #expect(quitResult == true)
        #expect(try await holding.value.isComplete)
        #expect(workspace.transferCommitTask == nil)
        #expect(workspace.transferTask == nil)
        #expect(workspace.displayedJobStatus?.phase == .stopped)
        #expect(!FileManager.default.fileExists(atPath: published.path))

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.saved.copyPhotoOptions == options)
        let reopenedOperations = try #require(reopened.operations)
        let jobs = try await reopenedOperations.jobs()
        let unfinished = try #require(jobs.first { $0.id != holder.id })
        #expect(jobs.count == 2)
        #expect(workspace.currentJob?.id == unfinished.id)
        #expect(unfinished.completedCount == 0)
        #expect(unfinished.items.map(\.destination) == [published])
        let logged = try #require(try await reopened.readTransferRecovery(jobID: unfinished.id))
        #expect(logged.unfinishedFiles.count == 1)
        reopened.selectAll()
        reopened.beginCopyPhotos()
        let freshDraft = try #require(reopened.copyDraft)
        await (try #require(reopened.previewTransfer(freshDraft))).value
        await (try #require(reopened.commitTransfer(freshDraft))).value
        await reopened.transferTask?.value
        #expect(reopened.currentJob?.isComplete == true)
        #expect(reopened.currentJob?.id != unfinished.id)
        #expect(try await reopenedOperations.job(id: unfinished.id)?.completedCount == 0)
        #expect(try Data(contentsOf: published) == sourceBytes)
        #expect(try Data(contentsOf: fixture.photos.appending(path: "Frame.JPG")) == sourceBytes)
    }

    @Test func appliesTheSavedTemplateOnlyToTheCopiedSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = [
            "Frame.ARW": Data("camera raw".utf8),
            "Frame.JPG": Data("paired JPEG".utf8),
            "Frame.xmp": Data(Self.sidecar.utf8)
        ]
        try fixture.writeSources(originals)
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.close(tab) }
        var template = CaptionTemplate(
            caption: "Editorial: ", keywordText: "after the concert",
            iptc: [.city: .set(.text("Boston")), .contactEmail: .set(.text("desk@example.com"))]
        )
        template.setAction(.prefix, for: .caption)
        template.setAction(.clear, for: .headline)
        #expect(workspace.saveCurrentCaptionTemplate(template))
        workspace.selectAll()

        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "For Editor", components: .jpegOnly,
            applyTemplate: true
        )
        workspace.setCopyPhotoOptions(options, for: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.copyPreview)
        #expect(Set(preview.items.map { $0.destination.lastPathComponent }) == ["Frame.JPG", "Frame.xmp"])
        let reviewed = try #require(preview.items.first { $0.destination.pathExtension == "xmp" }?.metadataWrite)
        let fields = CopyMetadataReviewField.fields(in: reviewed)
        #expect(fields.first { $0.id == .common(.caption) }?.value == "Editorial: Source caption")
        #expect(fields.first { $0.id == .common(.headline) }?.value == "Clear")
        #expect(fields.first { $0.id == .common(.keywords) }?.value == "source keyword\nafter the concert")
        #expect(preview.items.first { $0.destination.pathExtension == "JPG" }?.metadataWrite == nil)
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))

        let preparing = try #require(workspace.commitTransfer(draft))
        await preparing.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let jobID = try #require(workspace.currentJob?.id)
        let operations = try #require(workspace.operations)
        #expect(try await operations.job(id: jobID)?.isComplete == true)
        let copied = try await workspace.metadata.read(preview.destination.appending(path: "Frame.xmp"))
        #expect(copied.metadata.caption == "Editorial: Source caption")
        #expect(copied.metadata.headline == "")
        #expect(copied.metadata.rating == 4)
        #expect(copied.metadata.label == "Blue")
        #expect(copied.metadata.keywords == ["source keyword", "after the concert"])
        #expect(copied.metadata.iptc == [.city: .text("Boston"), .contactEmail: .text("desk@example.com"),
                                         .locationAttribution: .text("")])
        #expect(try Data(contentsOf: preview.destination.appending(path: "Frame.JPG")) == originals["Frame.JPG"])
        for (name, data) in originals {
            #expect(try Data(contentsOf: fixture.photos.appending(path: name)) == data)
        }
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func copyUsesNamingValuesInMetadataEvenWhenNamesOmitTheSlug() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = ["First.JPG": Data("first source".utf8), "Second.JPG": Data("second source".utf8)]
        try fixture.writeSources(originals)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let template = try CaptionTemplate(importing: XMPPatch(
            headline: .set("{original} {date} {sequence}"),
            iptc: [.objectTitle: .set(.text("{slug}"))], templateVariableStyle: .frameReview
        ))
        let preset = try workspace.saveNamedCaptionTemplate(template, named: "Delivery")
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "Delivery", filenamePattern: "{original}_{date}_{sequence}",
            sequenceStart: 9, sequenceDigits: 3, applyTemplate: true, captionTemplateID: preset.id
        )
        workspace.setCopyPhotoOptions(options, for: draft)
        #expect(workspace.copyMetadataNamingVariables(for: options) == ["slug", "original", "date", "sequence"])
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(draft.error == TransferNamingError.missingSlug.localizedDescription)

        options.slug = "  FIELD-STUDY  "
        workspace.setCopyPhotoOptions(options, for: draft)
        await (try #require(workspace.previewTransfer(draft))).value
        let preview = try #require(draft.copyPreview, Comment(rawValue: draft.error ?? "Copy review unavailable"))
        let summary = CopyMetadataReviewField.summary(for: preview.items)
        #expect(summary.first { $0.id == .common(.headline) }?.value == "Varies by file")
        #expect(summary.first { $0.id == .iptc(.objectTitle) }?.value == "FIELD-STUDY")
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)

        let sidecars = preview.items.map(\.destination).filter { $0.pathExtension == "xmp" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(sidecars.count == 2)
        for (index, sidecar) in sidecars.enumerated() {
            let nameParts = sidecar.deletingPathExtension().deletingPathExtension().lastPathComponent.split(separator: "_")
            try #require(nameParts.count == 3)
            #expect(nameParts[0] == (index == 0 ? "First" : "Second"))
            #expect(nameParts[2] == (index == 0 ? "009" : "010"))
            let copied = try await workspace.metadata.read(sidecar)
            #expect(copied.metadata.iptc[.objectTitle] == .text("FIELD-STUDY"))
            #expect(copied.metadata.headline == nameParts.joined(separator: " "))
            #expect(preview.items.first { $0.destination == sidecar }?.metadataWrite?.patch.headline == .set(nameParts.joined(separator: " ")))
        }
        for (name, data) in originals {
            #expect(try Data(contentsOf: fixture.photos.appending(path: name)) == data)
            #expect(!FileManager.default.fileExists(atPath: fixture.photos.appending(path: name).deletingPathExtension()
                .appendingPathExtension("xmp").path))
        }
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func namedCopyTemplateIsFrozenAtReviewAndUnavailableNamesBlockPlanning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let photo = Data("original photo".utf8)
        try fixture.writeSources(["Frame.JPG": photo])
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.close(tab) }
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(CaptionTemplate(caption: "Current template"))
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Reviewed desk"), named: "Desk")
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        var options = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "Delivery", applyTemplate: true, captionTemplateID: UUID()
        )

        workspace.setCopyPhotoOptions(options, for: draft)
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(draft.error == CaptionTemplateLibraryError.missing.localizedDescription)
        #expect(draft.copyPreview == nil)

        options.captionTemplateID = named.id
        workspace.setCopyPhotoOptions(options, for: draft)
        workspace.saveCopyPhotoPreset("Delivery", from: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        _ = try workspace.renameNamedCaptionTemplate(named.id, to: "Renamed desk")
        _ = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Later desk"), named: "Renamed desk")
        await planning.value
        let preview = try #require(draft.copyPreview, Comment(rawValue: draft.error ?? "Copy review unavailable"))
        #expect(draft.review?.template.name == "Desk")
        #expect(workspace.saved.copyPhotoPresets?.first?.options.captionTemplateID == named.id)

        try workspace.deleteNamedCaptionTemplate(named.id)
        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        let copied = try await workspace.metadata.read(preview.destination.appending(path: "Frame.JPG.xmp"))
        #expect(copied.metadata.caption == "Reviewed desk")
        #expect(try Data(contentsOf: preview.destination.appending(path: "Frame.JPG")) == photo)
        #expect(!FileManager.default.fileExists(atPath: fixture.photos.appending(path: "Frame.xmp").path))
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test(arguments: [false, true])
    func inactiveCopyTemplateIsNamedInReviewAndKeepsExistingMetadata(useNamedTemplate: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let originals = [
            "Frame.JPG": Data("original photo".utf8),
            "Frame.xmp": Data(Self.sidecar.utf8),
            "Other.JPG": Data("another photo".utf8)
        ]
        try fixture.writeSources(originals)
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        defer { workspace.close(tab) }
        var template = CaptionTemplate(caption: "Dormant caption")
        template.setApplied(false, for: .common(.caption))
        #expect(template.hasStoredValues && !template.hasContent)
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(template)
        let named = useNamedTemplate ? try workspace.saveNamedCaptionTemplate(template, named: "Desk") : nil
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "Delivery", applyTemplate: true,
            captionTemplateID: named?.id
        )
        workspace.setCopyPhotoOptions(options, for: draft)
        workspace.saveCopyPhotoPreset("Delivery", from: draft)

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.copyPreview, Comment(rawValue: draft.error ?? "Copy review unavailable"))
        #expect(draft.review?.template.name == (named?.name ?? "Current Template"))
        #expect(draft.review?.template.hasChanges == false)
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))

        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        #expect(try fixture.contents(of: preview.destination) == originals)
        #expect(workspace.templateLibrary.current == template)
        #expect(workspace.templateLibrary.namedPresets.first == named)
        #expect(workspace.saved.copyPhotoPresets?.first?.options == options)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func legacyTemplateDecodesAndOnlyExplicitEditorialChangesAreApplied() throws {
        let old = Data(#"{"caption":"","headline":"","keywordText":"","appendKeywords":true,"creator":"","credit":"","copyright":""}"#.utf8)
        var template = try JSONDecoder().decode(CaptionTemplate.self, from: old)
        #expect(template.iptc.isEmpty)
        #expect(template.rating == nil)
        #expect(template.xmpLabel == nil)
        #expect(!template.hasContent)
        template.iptc = [.city: .unchanged, .rightsUsageTerms: .clear]
        #expect(template.hasContent)
        #expect(template.xmpPatch.iptc == [.rightsUsageTerms: .clear])
        template.rating = 0
        template.xmpLabel = .clear
        #expect(template.xmpPatch.rating == .set(0))
        #expect(template.xmpPatch.label == .clear)
        #expect(try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(template)) == template)
    }

    @Test func textActionsKeepTheirIntentWhenPersistedAndPreserveLegacyDefaults() throws {
        let old = Data(#"{"caption":"Old caption","headline":"Old headline","keywordText":"one, two","appendKeywords":true,"creator":"Old creator","credit":"Old credit","copyright":"Old copyright"}"#.utf8)
        var template = try JSONDecoder().decode(CaptionTemplate.self, from: old)
        #expect(template.xmpPatch.caption == .set("Old caption"))
        #expect(template.xmpPatch.captionPlacement == nil)
        #expect(template.xmpPatch.keywords == .append(["one", "two"]))

        template.setAction(.prefix, for: .caption)
        template.setAction(.leaveAsIs, for: .headline)
        template.setAction(.clear, for: .keywords)
        template.setAction(.clear, for: .creator)
        template.setAction(.clear, for: .credit)
        template.setAction(.clear, for: .copyright)
        let restored = try JSONDecoder().decode(CaptionTemplate.self, from: JSONEncoder().encode(template))
        #expect(restored == template)
        #expect(restored.headline == "Old headline")
        #expect(restored.xmpPatch.headline == .unchanged)
        #expect(restored.xmpPatch.captionPlacement == .prefix)
        #expect(restored.xmpPatch.creator == .set(""))
        #expect(restored.xmpPatch.credit == .set(""))
        #expect(restored.xmpPatch.copyright == .set(""))
        #expect(restored.xmpPatch.keywords == .replace([]))

        var empty = CaptionTemplate()
        empty.setAction(.append, for: .caption)
        empty.setAction(.append, for: .keywords)
        #expect(!empty.hasContent)
        empty.setAction(.replace, for: .caption)
        #expect(empty.hasContent)
        #expect(empty.xmpPatch.caption == .set(""))
    }

    @Test func savedPresetReopensForReviewAndCanBeDeletedWithoutCopying() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeSources(["Frame.ARW": Data("original frame".utf8)])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCopyPhotos()
        let draft = try #require(workspace.copyDraft)
        let options = CopyPhotoOptions(
            destination: .sourceSubfolder, subfolderPattern: "Delivered", filenamePattern: "{slug}_{sequence}",
            slug: "Concert", sequenceStart: 3, components: .rawOnly,
            includeAudio: false, collision: .unique
        )
        workspace.setCopyPhotoOptions(options, for: draft)
        workspace.saveCopyPhotoPreset("Editorial delivery", from: draft)
        await workspace.writeTask?.value

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        let preset = try #require(reopened.saved.copyPhotoPresets?.first)
        #expect(preset.name == "Editorial delivery")
        #expect(preset.options == options)
        reopened.selectAll()
        reopened.beginCopyPhotos()
        let review = try #require(reopened.copyDraft)
        reopened.loadCopyPhotoPreset(preset, in: review)
        #expect(review.copyOptions == options.copyOnly)
        #expect(review.copyPreview == nil)
        #expect(reopened.transferTask == nil)
        let planning = try #require(reopened.previewTransfer(review))
        await planning.value
        let preview = try #require(review.copyPreview)
        #expect(preview.items.map { $0.destination.lastPathComponent } == ["Frame.ARW"])
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))

        reopened.deleteCopyPhotoPreset(preset)
        await reopened.writeTask?.value
        let latest = testWorkspace(supportDirectory: fixture.support)
        #expect(latest.saved.copyPhotoPresets?.isEmpty ?? true)
        let operations = try #require(latest.operations)
        #expect(try await operations.jobs().isEmpty)
    }

    private func jpeg(_ color: NSColor) throws -> Data {
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.setColor(color, atX: 0, y: 0)
        return try #require(image.representation(using: .jpeg, properties: [:]))
    }

    private func fileIdentity(_ file: URL) throws -> NSNumber {
        try #require(FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber)
    }

    private func visibleFiles(in directory: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    private static let sidecar = """
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="4" xmp:Label="Blue">
          <dc:subject><rdf:Bag><rdf:li>source keyword</rdf:li></rdf:Bag></dc:subject>
          <dc:description><rdf:Alt><rdf:li xml:lang="x-default">Source caption</rdf:li></rdf:Alt></dc:description>
        </rdf:Description>
      </rdf:RDF>
    </x:xmpmeta>
    """

    private struct Fixture {
        let root: URL
        let photos: URL
        let support: URL
        let preferences: String

        init() throws {
            let identity = UUID().uuidString
            root = testPrivateDirectory
                .appending(path: "frame-review-copy-photos-" + identity, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            preferences = testDefaultsDomain("FrameReviewCopyPhotosTests." + identity)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        }

        func remove() {
            UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
            try? FileManager.default.removeItem(at: root)
        }

        func writeSources(_ sources: [String: Data]) throws {
            for (name, data) in sources { try data.write(to: photos.appending(path: name)) }
        }

        func contents(of directory: URL) throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return try Dictionary(uniqueKeysWithValues: names.map { name in
                (name, try Data(contentsOf: directory.appending(path: name)))
            })
        }

        @MainActor
        func open(transferFault: @escaping FileOperations.FaultInjection = { _, _ in }) async throws -> (Workspace, ReviewTab) {
            let defaults = try #require(UserDefaults(suiteName: preferences))
            let workspace = testWorkspace(
                supportDirectory: support, transferFault: transferFault, folderAccess: FolderAccess(defaults: defaults)
            )
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.completedOnce)
            return (workspace, tab)
        }
    }
}
