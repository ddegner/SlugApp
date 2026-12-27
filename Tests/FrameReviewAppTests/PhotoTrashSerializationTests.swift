import AppKit
import Foundation
@testable import FrameReviewApp
@testable import FrameReviewCore
import os
import Testing

@MainActor
struct PhotoTrashSerializationTests {
    @Test(arguments: [nil, LocalMark(label: .blue, usesStemID: false), LocalMark(picked: true, usesStemID: false)])
    func trashReplayKeepsRAWAndTIFFMarksSeparate(tiffMark: LocalMark?) async throws {
        let fixture = try TrashFixture(names: ["Frame.NEF", "Frame.tif"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        await tab.allRatingsTask?.value
        let raw = try #require(tab.captures.first { $0.filename == "Frame.NEF" })
        let tiff = try #require(tab.captures.first { $0.filename == "Frame.tif" })
        let rawMark = LocalMark(picked: true, usesStemID: true)
        workspace.marksStore.setLocalMark(rawMark, for: raw.id)
        workspace.marksStore.setLocalMark(tiffMark, for: tiff.id)

        func checkPhotos(rawPresent: Bool) async throws {
            while let scan = tab.scanTask { await scan.value }
            await tab.allRatingsTask?.value
            let current = try #require(tab.captures.first { $0.filename == tiff.filename })
            let mark = workspace.marksStore.entry(for: current.id).localMark
            var expected = tiffMark
            expected?.usesStemID = !rawPresent
            #expect(mark == expected)
            try #require(tab.captures.count == (rawPresent ? 2 : 1))
            if rawPresent {
                let restored = try #require(tab.captures.first { $0.filename == raw.filename })
                #expect(workspace.marksStore.entry(for: restored.id).localMark == rawMark)
            }
        }

        workspace.requestPhotoTrash([raw], in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        try await checkPhotos(rawPresent: false)
        for direction in [ReviewHistoryDirection.undo, .redo, .undo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            try await checkPhotos(rawPresent: direction == .undo)
        }
    }

    enum RestoredTIFFScenario: CaseIterable { case open, reopened, newerMark }

    @Test(arguments: RestoredTIFFScenario.allCases)
    func redoTrashFollowsRestoredTIFFsWhenRAWsArrive(_ scenario: RestoredTIFFScenario) async throws {
        let fixture = try TrashFixture(names: ["First.tif", "Second.tif"])
        defer { fixture.remove() }
        let (workspace, original) = await fixture.open()
        await original.allRatingsTask?.value
        let photos = original.captures
        try #require(photos.count == 2)
        var marks = [LocalMark(label: .blue, usesStemID: true), LocalMark(picked: true, label: .green, usesStemID: true)]
        for (photo, mark) in zip(photos, marks) { workspace.marksStore.setLocalMark(mark, for: photo.id) }
        workspace.requestPhotoTrash(photos, in: original, window: .contactSheet)
        await workspace.dropTransferTask?.value
        while let scan = original.scanTask { await scan.value }
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        while let scan = original.scanTask { await scan.value }
        try #require(workspace.reviewUndoHistory.next(.redo) != nil)

        if scenario == .newerMark {
            marks[0].label = .red
            workspace.marksStore.setLocalMark(marks[0], for: photos[0].id)
        }
        if scenario == .reopened { workspace.close(original) }
        for photo in photos {
            try Data([1]).write(to: photo.primary.url.deletingPathExtension().appendingPathExtension("NEF"))
        }
        let tab: ReviewTab
        if scenario == .reopened {
            (_, tab) = await fixture.open()
        } else {
            tab = original
            workspace.scan(tab)
        }
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        let rawMark = LocalMark(label: .green, usesStemID: true)
        for index in photos.indices {
            let photo = photos[index]
            let tiff = try #require(tab.captures.first { $0.filename == photo.filename })
            try #require(tiff.usesFilenameID && tab.byID[photo.id]?.primary.kind == .raw)
            marks[index].usesStemID = false
            #expect(workspace.marksStore.entry(for: tiff.id).localMark == marks[index])
            #expect(workspace.marksStore.entry(for: photo.id).localMark == nil)
            workspace.marksStore.setLocalMark(rawMark, for: photo.id)
        }

        for direction in [ReviewHistoryDirection.redo, .undo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            while let scan = tab.scanTask { await scan.value }
            let present = direction == .undo || scenario == .newerMark
            for (photo, mark) in zip(photos, marks) {
                let id = PhotoCapture.fileID(photo.primary.url)
                #expect(FileManager.default.fileExists(atPath: photo.primary.url.path) == present)
                #expect(workspace.marksStore.entry(for: id).localMark == (present ? mark : nil))
                #expect(workspace.marksStore.entry(for: photo.id).localMark == rawMark)
            }
            if scenario == .newerMark { break }
        }
    }

    @Test func undoBeforeTheNextScanKeepsThePinnedTIFF() async throws {
        let fixture = try TrashFixture(names: ["Frame.tif"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let tiff = try #require(tab.captures.first)
        tab.choose(tiff.id, extending: false, toggling: false)
        tab.reference = tiff.id
        workspace.suspendFolderBrowserContext(tab)
        let source = fixture.root.appending(path: "Frame.NEF")
        try Data([1]).write(to: source)
        let photo = try #require(try PhotoLibrary.currentCapture(containing: source))
        let selection = PhotoFileSelection([photo], lease: FolderLease(fixture.root))
        let destination = PhotoDropDestination(fixture.photos, workspace: workspace)
        try #require(workspace.receivePhotoDrop(selection, into: destination, move: false))
        await workspace.dropTransferTask?.value
        try #require(tab.reference == PhotoCapture.fileID(tiff.primary.url))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        workspace.resumeFolderBrowserContext(tab)
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.selection == [tiff.id])
        #expect(tab.pinned?.primary == tiff.primary)
        #expect(tab.visibleArrivals.isEmpty)
        #expect(!tab.hasVerifiedChanges)
    }

    enum CopyScenario: CaseIterable { case existingRAW, laterRAW, ingestTogether }

    @Test(arguments: CopyScenario.allCases)
    func undoCopyWaitsForPendingPasteOnIndependentTIFF(_ scenario: CopyScenario) async throws {
        let fixture = try TrashFixture(names: scenario == .existingRAW ? ["Frame.NEF"] : [])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let card = fixture.root.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let source = card.appending(path: "Frame.tif")
        let bytes = Data("TIFF".utf8)
        try bytes.write(to: source)
        if scenario == .ingestTogether {
            let raw = card.appending(path: "Frame.NEF")
            try Data("Frame.NEF".utf8).write(to: raw)
            let operations = try #require(workspace.operations)
            let plan = try await operations.previewIngest(groups: [IngestGroup(files: [raw]), IngestGroup(files: [source])],
                                                          primary: fixture.photos)
            let job = try await operations.confirmIngest(plan, after: .openFirst)
            try workspace.launchConfirmedIngest(job, sources: [FolderLease(card)], primary: tab.lease, backup: nil,
                                                activationRevision: workspace.ingestTabActivationRevision)
            await workspace.transferTask?.value
        } else {
            let photo = try #require(try PhotoLibrary.currentCapture(containing: source))
            let selection = PhotoFileSelection([photo], lease: FolderLease(card))
            let destination = PhotoDropDestination(fixture.photos, workspace: workspace)
            try #require(workspace.receivePhotoDrop(selection, into: destination, move: false))
            await workspace.dropTransferTask?.value
        }
        while let scan = tab.scanTask { await scan.value }
        if scenario == .laterRAW {
            try Data("Frame.NEF".utf8).write(to: fixture.photos.appending(path: "Frame.NEF"))
            workspace.scan(tab)
            while let scan = tab.scanTask { await scan.value }
        }
        let copy = try #require(tab.captures.first { $0.filename == source.lastPathComponent })
        let action = try #require(workspace.reviewUndoHistory.next(.undo))
        if scenario == .ingestTogether {
            #expect(action.name == "Ingest")
            #expect(action.targets == Set(tab.captures.map(\.id)))
        } else {
            #expect(action.targets == [copy.id])
        }
        let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "Proposed caption"), creators: [])
        let paste = SingleEditorialPaste(tabID: tab.id, capture: copy, expectedSidecarVersion: .missing,
                                        clipboard: EditorialClipboard(sourceName: "Other.jpg", snapshot: snapshot),
                                        fields: [.metadata(.caption)])
        workspace.editorialPastes[copy.id] = paste
        try #require(workspace.hasPendingEditorialPaste(for: copy.id))

        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.reviewUndoHistory.next(.undo) === action)
        #expect(workspace.editorialPastes[copy.id] === paste)
        #expect((try? Data(contentsOf: copy.primary.url)) == bytes)

        workspace.discardEditorialPaste(for: copy)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        while let scan = tab.scanTask { await scan.value }
        #expect(!FileManager.default.fileExists(atPath: copy.primary.url.path))
        #expect(try Data(contentsOf: source) == bytes)
        let rawCopy = fixture.photos.appending(path: "Frame.NEF")
        #expect(FileManager.default.fileExists(atPath: rawCopy.path) == (scenario != .ingestTogether))
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        while let scan = tab.scanTask { await scan.value }
        #expect(try Data(contentsOf: copy.primary.url) == bytes)
        #expect(try Data(contentsOf: rawCopy) == Data("Frame.NEF".utf8))
    }

    @Test func unavailableDestinationKeepsUndoUntilItsPhotosCanBeIdentified() async throws {
        let fixture = try TrashFixture(names: ["Frame.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let operations = try #require(workspace.operations)
        let card = fixture.root.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let source = card.appending(path: "Frame.tif")
        try Data([1]).write(to: source)
        let plan = try await operations.previewIngest(groups: [IngestGroup(files: [source])], primary: fixture.photos)
        let job = try await operations.confirmIngest(plan, after: .openFirst)
        let copied = try await operations.run(jobID: job.id)
        try #require(copied.isComplete)
        let action = workspace.beginReviewAction("Ingest", leases: [tab.lease], targets: [], id: job.id)
        let away = fixture.root.appending(path: "Disconnected", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: fixture.photos, to: away)
        await workspace.retainVerifiedCopies(copied, history: action)
        try #require(action.unresolvedFiles != nil)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.reviewUndoHistory.next(.undo) === action)
        try FileManager.default.moveItem(at: away, to: fixture.photos)
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        let tiff = try #require(tab.captures.first { $0.filename == source.lastPathComponent })
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(action.unresolvedFiles == nil)
        #expect(workspace.reviewUndoHistory.next(.redo) === action)
        #expect(!FileManager.default.fileExists(atPath: tiff.primary.url.path))
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: tiff.primary.url) == Data([1]))
    }

    @Test(arguments: [0, 1, 2])
    func undoCopyProtectsOnlyOverlappingBatchPastes(_ overlap: Int) async throws {
        let fixture = try TrashFixture(names: ["Frame.NEF", "Other.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let originals = tab.captures
        let sources = try ["Frame.tif", "Other.tif"].map { name in
            let url = fixture.root.appending(path: name)
            try Data(name.utf8).write(to: url)
            return try #require(try PhotoLibrary.currentCapture(containing: url))
        }
        let input = PhotoFileSelection(sources, lease: FolderLease(fixture.root))
        let destination = PhotoDropDestination(fixture.photos, workspace: workspace)
        try #require(workspace.receivePhotoDrop(input, into: destination, move: false))
        await workspace.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        let copies = tab.captures.filter { $0.filename.hasSuffix(".tif") }
        try #require(copies.count == 2)
        let action = try #require(workspace.reviewUndoHistory.next(.undo))
        tab.selection = Set(copies.prefix(overlap).map(\.id) + originals.prefix(2 - overlap).map(\.id))
        workspace.refreshSelectionMetadata(in: .grid)
        workspace.rememberMetadataPasteFields([.metadata(.caption)])
        let snapshot = EditorialMetadataSnapshot(values: XMPMetadata(caption: "Pending"), creators: [])
        try #require(workspace.stageSelectionMetadataPaste(.init(sourceName: "Other.jpg", snapshot: snapshot)))
        defer { workspace.discardSelectionMetadataEdits() }
        let session = try #require(workspace.selectionMetadataSession)
        try #require(session.isDirty)

        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.reviewUndoHistory.next(overlap == 0 ? .redo : .undo) === action)
        #expect(session.isDirty)
        for copy in copies {
            #expect(FileManager.default.fileExists(atPath: copy.primary.url.path) == (overlap > 0))
        }
        for raw in originals { #expect(try Data(contentsOf: raw.primary.url) == Data(raw.filename.utf8)) }
        if overlap == 0 {
            workspace.discardSelectionMetadataEdits()
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
        }
    }

    @Test func trashStartsImmediatelyAndUndoRestoresCurrentSidecars() async throws {
        let fixture = try TrashFixture(names: ["Pair.NEF", "Pair.JPG", "Pair.acr", "Other.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let pair = try #require(tab.captures.first { $0.isPair })
        let adjustment = fixture.photos.appending(path: "Pair.acr")
        let latest = Data("Outside edit".utf8)
        try latest.write(to: adjustment, options: .atomic)
        try latest.write(to: pair.sidecar, options: .atomic)
        workspace.requestPhotoTrash([pair], in: tab, window: .contactSheet)
        #expect(!workspace.hasReviewModal)
        #expect(tab.visible.map(\.filename) == ["Other.JPG"])
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        #expect(tab.captures.map(\.filename) == ["Other.JPG"])
        #expect(!FileManager.default.fileExists(atPath: adjustment.path))
        #expect(!FileManager.default.fileExists(atPath: pair.sidecar.path))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: adjustment) == latest)
        #expect(try Data(contentsOf: pair.sidecar) == latest)
        #expect(try Data(contentsOf: pair.primary.url) == Data("Pair.NEF".utf8))
    }

    @Test func trashCannotStartWhileSamePhotoMetadataReplayIsRunning() async throws {
        let gate = PublishGate()
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"], metadataWriter: XMPStore(beforePublish: gate.pause))
        defer {
            gate.resumeAll()
            fixture.remove()
        }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let a = try #require(tab.captures.first { $0.filename == "A.JPG" })
        tab.choose(a.id, extending: false, toggling: false)

        workspace.preferences.metadataWriteMode = .sidecar
        let rateTask = try #require(workspace.rate(4, surfaceMode: .grid))
        await rateTask.value
        try #require(workspace.reviewUndoHistory.next(.undo) != nil)

        gate.arm(pauses: 1)
        workspace.runReviewHistory(.undo)
        try await gate.waitUntilEntered()

        #expect(workspace.reviewHistoryBlocksWrites(to: a.id))
        #expect(workspace.deliverySelection(in: .grid) == nil)
        #expect(workspace.newTransferPlanBlock(for: [a.primary.url]) != nil)
        #expect(workspace.newTransferPlanBlock(for: [fixture.photos.appending(path: "B.JPG")]) == nil)
        #expect(workspace.folderMetadataBlock(for: [fixture.photos], at: .accepting) != nil)
        #expect(!workspace.canMovePhotosToTrash([a], in: tab))
        workspace.requestPhotoTrash([a], in: tab, window: .contactSheet)
        #expect(workspace.dropTransferTask == nil)

        gate.resumeAll()
        await workspace.reviewUndoTask?.value
        #expect(!workspace.reviewHistoryBlocksWrites(to: a.id))
        #expect(workspace.deliverySelection(in: .grid)?.map(\.id) == [a.id])
        #expect(workspace.newTransferPlanBlock(for: [a.primary.url]) == nil)
        #expect(workspace.canMovePhotosToTrash([a], in: tab))
    }

    @Test func heldTrashBlocksSamePhotoMetadataAndTagUndoWhileDisjointEditsProceed() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let a = try #require(tab.captures.first { $0.filename == "A.JPG" })
        let b = try #require(tab.captures.first { $0.filename == "B.JPG" })

        workspace.preferences.metadataWriteMode = .sidecar
        tab.choose(a.id, extending: false, toggling: false)
        let rateTask = try #require(workspace.rate(3, surfaceMode: .grid))
        await rateTask.value
        await tab.scanTask?.value
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let settledA = try #require(tab.byID[a.id])
        try #require(workspace.reviewUndoHistory.next(.undo)?.name.contains("tag") == true)

        let prepGate = AsyncTrashGate()
        defer { prepGate.release() }
        workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: [settledA]) { _ in
            await prepGate.wait()
        }

        let trashGate = AsyncTrashGate()
        defer { trashGate.release() }

        let worker = try #require(workspace.operations)
        let trash = fixture.root
        workspace.requestPhotoTrash([settledA], in: tab, window: .contactSheet) { captures, root, identity in
            await trashGate.wait()
            return try await worker.movePhotosToTrash(captures, under: root, expectedRoot: identity) { file in
                let destination = trash.appending(path: file.lastPathComponent)
                try FileManager.default.moveItem(at: file, to: destination)
                return destination
            }
        }

        // The earlier write still owns A on disk. Both windows already show B.
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == workspace.transferWorkflow.fileJobs.first?.status.id)
        #expect(workspace.pendingTrashCaptureIDs.contains(settledA.id))
        #expect(workspace.trashingPhotoIDs.isEmpty)
        #expect(tab.visible.map(\.id) == [b.id])
        #expect(tab.focus == b.id && tab.selection.isEmpty)
        #expect(FileManager.default.fileExists(atPath: a.primary.url.path))
        workspace.runReviewHistory(.undo)
        #expect(workspace.reviewUndoTask == nil)
        #expect(workspace.reviewStatusMessage.text == "Wait for Move to Trash to finish.")
        #expect(workspace.marksStore.entry(for: settledA.id).isTagged)
        #expect(workspace.editableInspectorCapture(settledA, in: tab) == nil)

        // The worker can now touch A. The photographer is free to keep working on B.
        prepGate.release()
        try await trashGate.waitUntilEntered()
        #expect(workspace.trashingPhotoIDs.contains(settledA.id))
        #expect(tab.previewFrames.map(\.id) == [b.id])
        workspace.runReviewHistory(.undo)
        #expect(workspace.reviewUndoTask == nil)
        #expect(workspace.reviewStatusMessage.text == "Wait for Move to Trash to finish.")

        // Disjoint tag mark + inspector edit + autosave on B proceed while A is actively trashing.
        tab.choose(b.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        #expect(workspace.marksStore.entry(for: b.id).displayedTag)
        await workspace.metadataSaves.drainWrites()
        let currentB = try #require(tab.byID[b.id])
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        #expect(workspace.editableInspectorCapture(currentB, in: tab) != nil)
        workspace.updateInspectorMetadata(currentB, in: tab, surfaceMode: .grid) { $0.caption = "Disjoint B caption" }
        #expect(workspace.drafts[b.id]?.value.caption == "Disjoint B caption")
        try await workspace.flushMetadataAutosaves(for: [currentB])
        #expect(try await workspace.metadata.read(b.sidecar).metadata.caption == "Disjoint B caption")

        trashGate.release()
        await workspace.dropTransferTask?.value
        #expect(workspace.pendingTrashCaptureIDs.isEmpty)
        #expect(workspace.trashingPhotoIDs.isEmpty)
        #expect(workspace.displayedJobStatus?.phase == .done)
    }

    @Test(arguments: [false, true])
    func delayedTrashRestoresSurvivorsWithoutStealingLaterReviewChoices(stop: Bool) async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG", "C.JPG", "D.JPG"])
        let gate = AsyncTrashGate()
        defer { gate.release(); fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let photos = tab.visible
        try #require(photos.count == 4)
        for photo in photos { workspace.marksStore.setLocalMark(LocalMark(picked: true), for: photo.id) }
        let target = photos[1]
        tab.mode = .survey
        workspace.refreshSurvey(in: tab)
        tab.chooseSurvey(target.id)
        tab.holdFocusedFrame()
        workspace.requestPhotoTrash([target], in: tab, window: .preview) { _, _, _ in
            await gate.wait()
            try Task.checkCancellation()
            throw CocoaError(.fileWriteNoPermission)
        }
        let job = try #require(workspace.transferWorkflow.fileJobs.first?.status)
        #expect(tab.visible.map(\.id) == [photos[0].id, photos[2].id, photos[3].id])
        #expect(tab.survey.frames == tab.visible)
        #expect(tab.focus == photos[2].id && tab.survey.focus == photos[2].id)
        #expect(tab.selection.isEmpty && tab.anchor == nil)
        try await gate.waitUntilEntered()
        tab.chooseSurvey(photos[3].id)
        tab.reverse = true
        tab.updateVisible(marks: workspace.marksStore.displaySnapshot, ratings: workspace.ratings)
        #expect(!tab.visible.contains(target) && !tab.survey.frames.contains(target))
        if stop { workspace.stopJob(job) }
        gate.release()
        await workspace.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        #expect(workspace.jobOutcomes.first { $0.id == job.id }?.phase == (stop ? .stopped : .failed))
        #expect(tab.visible.contains(target) && tab.survey.frames.contains(target))
        #expect(tab.selection == [photos[3].id])
        #expect(tab.survey.focus == photos[3].id && tab.focus == photos[3].id)
        #expect(workspace.reviewUndoHistory.next(.undo) == nil)
        #expect(try Data(contentsOf: target.primary.url) == Data("B.JPG".utf8))
    }

    @Test func trashFollowsAnAcceptedRenameBeforeEitherWorkerCanStart() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"])
        let gate = AsyncTrashGate()
        defer { gate.release(); fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let photo = try #require(tab.visible.first)
        let worker = try #require(workspace.operations)
        let read = PhotoFileSelection([photo], lease: tab.lease)
        workspace.acceptFileCommand(read)
        defer { workspace.finishFileCommand(read) }
        let renamed = fixture.photos.appending(path: "Approved.JPG")
        let rename = try #require(workspace.renamePhotoInline(photo, stem: "Approved", in: tab))
        workspace.requestPhotoTrash([photo], in: tab, window: .contactSheet) { photos, root, identity in
            #expect(photos.map(\.filename) == ["Approved.JPG"])
            await gate.wait()
            return try await worker.movePhotosToTrash(photos, under: root, expectedRoot: identity)
        }
        let trash = try #require(workspace.dropTransferTask)
        #expect(tab.visible.map(\.filename) == ["B.JPG"])
        #expect(FileManager.default.fileExists(atPath: photo.primary.url.path))
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
        workspace.finishFileCommand(read)
        await rename.value
        try await gate.waitUntilEntered()
        #expect(tab.visible.map(\.filename) == ["B.JPG"])
        #expect(try Data(contentsOf: renamed) == Data("A.JPG".utf8))
        gate.release()
        await trash.value
        while let scan = tab.scanTask { await scan.value }
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
        #expect(tab.visible.map(\.filename) == ["B.JPG"])
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: renamed) == Data("A.JPG".utf8))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: photo.primary.url) == Data("A.JPG".utf8))
    }

    @Test(arguments: ["neither", "first", "second", "quit"])
    func consecutiveTrashCommandsKeepSeparateStopsAndUndo(stop: String) async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG", "C.JPG"])
        let gate = AsyncTrashGate()
        defer { gate.release(); fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let worker = try #require(workspace.operations)
        let photos = tab.visible
        try #require(photos.count == 3)
        workspace.requestPhotoTrash([photos[0]], in: tab, window: .contactSheet) { photos, root, identity in
            await gate.wait()
            try Task.checkCancellation()
            return try await worker.movePhotosToTrash(photos, under: root, expectedRoot: identity)
        }
        try await gate.waitUntilEntered()
        tab.choose(photos[1].id, extending: false, toggling: false)
        try #require(workspace.canMovePhotosToTrash([photos[1]], in: tab))
        workspace.requestPhotoTrash([photos[1]], in: tab, window: .contactSheet)
        #expect(tab.visible == [photos[2]])
        #expect(tab.focus == photos[2].id)
        let ids = workspace.transferWorkflow.fileJobs.map(\.status.id)
        let jobs = workspace.displayedJobStatuses.filter { ids.contains($0.id) }
        try #require(jobs.count == 2)
        #expect(jobs.map(\.isQueued) == [false, true])
        #expect(workspace.pendingTrashCaptureIDs == Set(photos.prefix(2).map(\.id)))
        #expect(workspace.trashingPhotoIDs == [photos[0].id])
        if stop == "quit" {
            let quit = workspace.prepareToQuit { $0 == .stopTransfer(isRename: false) }
            let deadline = ContinuousClock.now + .seconds(3)
            while workspace.transferWorkflow.fileJobs.contains(where: { !$0.task.isCancelled }),
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(workspace.transferWorkflow.fileJobs.allSatisfy { $0.task.isCancelled })
            gate.release()
            #expect(await quit.value)
            #expect(workspace.pendingTrashCaptureIDs.isEmpty)
            #expect(photos.allSatisfy { FileManager.default.fileExists(atPath: $0.primary.url.path) })
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            return
        }
        if stop != "neither" { workspace.stopJob(jobs[stop == "first" ? 0 : 1]) }
        await Task.yield()
        #expect(photos.allSatisfy { FileManager.default.fileExists(atPath: $0.primary.url.path) })
        gate.release()
        await workspace.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        let stopped = ["first", "second"].firstIndex(of: stop)
        #expect(tab.visible == photos.enumerated().compactMap { $0.offset == stopped || $0.offset == 2 ? $0.element : nil })
        #expect(workspace.pendingTrashCaptureIDs.isEmpty)
        for index in [1, 0] {
            let outcome = workspace.jobOutcomes.first { $0.id == jobs[index].id }
            #expect(outcome?.phase == (index == stopped ? .stopped : .done))
            guard index != stopped else { continue }
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == jobs[index].id)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            while let scan = tab.scanTask { await scan.value }
            #expect(try Data(contentsOf: photos[index].primary.url) == Data(photos[index].filename.utf8))
        }
        #expect(workspace.reviewUndoHistory.next(.undo) == nil)
    }

    @Test func trashBeforeThePriorRefreshKeepsVerifiedRemovalsHidden() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG", "C.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let photos = tab.visible
        try #require(photos.count == 3)
        // Keep the old scan until both commands have finished.
        workspace.suspendFolderBrowserContext(tab)
        workspace.requestPhotoTrash([photos[0]], in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        try #require(!FileManager.default.fileExists(atPath: photos[0].primary.url.path))
        workspace.requestPhotoTrash([photos[1]], in: tab, window: .contactSheet) { _, _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        #expect(tab.visible == [photos[2]])
        await workspace.dropTransferTask?.value
        #expect(tab.visible == [photos[1], photos[2]])
        workspace.resumeFolderBrowserContext(tab)
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.visible == [photos[1], photos[2]])
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: photos[0].primary.url) == Data("A.JPG".utf8))
    }

    @Test func trashProjectsOnlyAfterThePasteDecisionAndSurvivesARefresh() async throws {
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG", "C.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let target = try #require(tab.visible.first)
        tab.choose(target.id, extending: false, toggling: false)
        // Keep an earlier read open through the decision and the next scan.
        let read = PhotoFileSelection([target], lease: tab.lease)
        workspace.acceptFileCommand(read)
        defer { workspace.finishFileCommand(read) }
        let caption = InspectorField.metadata(.caption)
        let clipboard = EditorialClipboard(sourceName: "Source.jpg", snapshot: .init(values: XMPMetadata(caption: "Checked"), creators: []))
        let version = try await workspace.metadata.read(target.sidecar).version
        workspace.editorialPastes[target.id] = SingleEditorialPaste(
            tabID: tab.id, capture: target, expectedSidecarVersion: version, clipboard: clipboard, fields: [caption]
        )
        workspace.requestPhotoTrash([target], in: tab, window: .contactSheet)
        let choice = try #require(workspace.selectionMetadataState.departure)
        #expect(tab.visible.contains(target) && workspace.dropTransferTask == nil)
        workspace.resolveSelectionMetadataDeparture(choice, decision: .discard)
        try #require(workspace.selectionMetadataState.departure == nil && workspace.dropTransferTask != nil)
        #expect(!tab.visible.contains(target) && !tab.captures.contains(target))
        try Data([1]).write(to: fixture.photos.appending(path: "Arrival.jpg"))
        workspace.scan(tab)
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.visible.map(\.filename) == ["Arrival.jpg", "B.JPG", "C.JPG"])
        #expect(tab.focused?.filename == "B.JPG")
        #expect(FileManager.default.fileExists(atPath: target.primary.url.path))
        workspace.finishFileCommand(read)
        await workspace.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        #expect(tab.focused?.filename == "B.JPG")
        #expect(!FileManager.default.fileExists(atPath: target.primary.url.path))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: target.primary.url) == Data("A.JPG".utf8))
    }

    @Test(arguments: [false, true])
    func trashWaitsForAnEarlierSaveAndUndoRestoresIt(closeTab: Bool) async throws {
        let gate = PublishGate()
        let fixture = try TrashFixture(names: ["A.JPG", "B.JPG"], metadataWriter: XMPStore(beforePublish: gate.pause))
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let frame = try #require(tab.visible.first)
        tab.choose(frame.id, extending: false, toggling: false)
        gate.arm(pauses: 1)
        defer { gate.resumeAll() }
        let save = try #require(workspace.rate(4, surfaceMode: .grid))
        try await gate.waitUntilEntered()
        workspace.requestPhotoTrash([frame], in: tab, window: .contactSheet)
        let requestID = try #require(workspace.transferWorkflow.fileJobs.first?.status.id)
        #expect(!workspace.canWriteMetadata(for: frame, in: tab))
        #expect(tab.visible.map(\.filename) == ["B.JPG"])
        #expect(tab.focused?.filename == "B.JPG")
        if closeTab { workspace.close(tab) }
        gate.resumeAll()
        await save.value
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        #expect(workspace.jobOutcomes.first(where: { $0.id == requestID })?.phase == .done)
        #expect(!FileManager.default.fileExists(atPath: frame.primary.url.path))
        #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: frame.primary.url) == Data("A.JPG".utf8))
        #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == 4)
        if !closeTab {
            await tab.scanTask?.value
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == nil)
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == 4)
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: frame.primary.url.path))
            #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == 4)
        }
    }

    @Test(arguments: [false, true])
    func undoDuplicateAfterRestoringFromTrashOnlyAcceptsSlugRevisions(outsideEdit: Bool) async throws {
        let fixture = try TrashFixture(names: ["A.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let original = try #require(tab.captures.first)
        tab.selection = [original.id]
        let duplicateAction = workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid)
        try #require(duplicateAction.isEnabled)
        tab.selection = []
        duplicateAction.perform()
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        let duplicate = try #require(tab.captures.first { $0.id != original.id })
        let copied = duplicate.primary.url
        workspace.requestPhotoTrash([duplicate], in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        try #require(!FileManager.default.fileExists(atPath: copied.path))
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        await tab.scanTask?.value
        try #require(try Data(contentsOf: copied) == Data("A.JPG".utf8))
        if outsideEdit { try Data("Edit".utf8).write(to: copied, options: .atomic) }
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: original.primary.url) == Data("A.JPG".utf8))
        #expect((try? Data(contentsOf: copied)) == (outsideEdit ? Data("Edit".utf8) : nil))
        if !outsideEdit {
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            #expect(try Data(contentsOf: copied) == Data("A.JPG".utf8))
        }
    }

    @Test(arguments: ["duplicate", "internalCopy", "finder", "folder", "control", "twice", "failure"])
    func copyUsesOnlyEditsAcceptedBeforeIt(route: String) async throws {
        let gate = PublishGate()
        let fixture = try TrashFixture(names: ["A.NEF"], metadataWriter: XMPStore(beforePublish: {
            try gate.pause()
            if route == "failure" { throw CocoaError(.fileWriteUnknown) }
        }))
        defer { gate.resumeAll(); fixture.remove() }
        let (w, tab) = await fixture.open()
        await tab.allRatingsTask?.value
        let original = try #require(tab.visible.first)
        let folder = fixture.root.appending(path: "Copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = w.access.authorize(fixture.root)
        tab.choose(original.id, extending: false, toggling: false)
        if route == "finder" { try await #require(w.rate(1, surfaceMode: .grid)).value }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        gate.arm(pauses: 1)
        let before = try #require(w.rate(2, surfaceMode: .grid))
        try await gate.waitUntilEntered()
        if route == "folder" {
            let request = try #require(w.previewFolderDrop([fixture.photos], into: folder, action: .copy))
            try #require(w.transferDroppedFolders(request))
        } else if route == "finder" {
            try #require(board.writeObjects([original.sidecar as NSURL]))
            try #require(w.receivePhotoDrop(board, into: folder, opensFolders: false, move: false))
        } else if route == "internalCopy" {
            try #require(w.receivePhotoDrop(PhotoFileSelection([original], lease: tab.lease),
                                          into: PhotoDropDestination(folder, workspace: w), move: false))
        } else {
            let action = w.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
        }
        let copying = try #require(w.dropTransferTask)
        let laterEdit = route != "control" && route != "failure"
        let after = laterEdit ? w.rate(5, surfaceMode: .grid) : nil
        if laterEdit { try #require(after != nil) }
        if route == "twice" {
            try #require(w.receivePhotoDrop(PhotoFileSelection([original], lease: tab.lease),
                                          into: PhotoDropDestination(folder, workspace: w), move: false))
        }
        gate.resumeAll()
        await before.value
        await copying.value
        await after?.value
        await w.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        if route == "failure" {
            #expect(w.jobOutcomes.contains { $0.phase == .failed })
            #expect(tab.captures.count == 1)
            #expect(w.metadataSaves.fileCommands.isEmpty)
            return
        }
        if route == "finder" { #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "A.NEF").path)) }
        if route == "twice" { #expect(try await w.metadata.read(folder.appending(path: "A.xmp")).metadata.rating == 5) }
        let sidecar: URL
        if route == "folder" { sidecar = folder.appending(path: "Photos/A.xmp") }
        else if route == "internalCopy" || route == "finder" { sidecar = folder.appending(path: "A.xmp") }
        else { sidecar = try #require(tab.captures.first { $0.id != original.id }).sidecar }
        let onOriginal = try await w.metadata.read(original.sidecar).metadata.rating
        let onCopy = try await w.metadata.read(sidecar).metadata.rating
        #expect(w.jobOutcomes.first?.phase == .done)
        #expect(w.metadataSaves.fileCommands.isEmpty)
        #expect(onOriginal == (route == "control" ? 2 : 5))
        #expect(onCopy == 2)
    }

    @Test func interruptedSidecarBlocksOnlyOutputsThatNeedIt() async throws {
        let fixture = try TrashFixture(names: ["A.NEF"])
        defer { fixture.remove() }
        let (w, tab) = await fixture.open()
        let photo = try #require(tab.visible.first)
        w.metadataSaves.interruptedSidecars[photo.id] = .init(id: UUID(), folder: fixture.photos,
            capture: photo, intendedVersion: .missing, writtenDraftValue: nil, fields: [.common(.caption)])
        #expect(w.executionHandoffBlock(for: photo) != nil)
        #expect(w.executionHandoffBlock(for: photo, filesOnly: [.xmp]) != nil)
        #expect(w.executionHandoffBlock(for: photo, filesOnly: [.raw]) == nil)
    }

    @Test(arguments: ["clipboard", "duplicate", "folder"])
    func laterTrashWaitsForEarlierCopy(route: String) async throws {
        let fixture = try TrashFixture(names: ["A.NEF"])
        defer { fixture.remove() }
        let (w, tab) = await fixture.open()
        let photo = try #require(tab.visible.first)
        tab.choose(photo.id, extending: false, toggling: false)
        let folder = fixture.root.appending(path: "Copy", directoryHint: .isDirectory)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var clipboard: Task<Bool, Never>?
        switch route {
        case "folder":
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = w.access.authorize(fixture.root)
            let request = try #require(w.previewFolderDrop([fixture.photos], into: folder, action: .copy))
            try #require(w.transferDroppedFolders(request))
        case "duplicate":
            let action = w.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
        default:
            clipboard = w.copyToClipboard([photo], board: board)
            try #require(clipboard != nil)
        }
        w.requestPhotoTrash([photo], in: tab, window: .contactSheet) { _, _, _ in throw CancellationError() }
        try #require(w.pendingTrashCaptureIDs.contains(photo.id))
        #expect(w.copyToClipboard([photo], board: board) == nil)
        await w.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        if let clipboard {
            #expect(await clipboard.value)
            #expect(board.string(forType: .string) == photo.filename)
        } else {
            let copy = route == "folder" ? folder.appending(path: "Photos/A.NEF")
                : try #require(tab.captures.first { $0.id != photo.id }).primary.url
            #expect(try Data(contentsOf: copy) == Data("A.NEF".utf8))
        }
        #expect(w.metadataSaves.fileCommands.isEmpty)
    }

    @Test(arguments: ["preview", "print"])
    func imageReadersKeepTheApprovedOriginalUntilRelease(route: String) async throws {
        let gate = AsyncTrashGate()
        let fixture = try TrashFixture(names: ["A.NEF"])
        defer { gate.release(); fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let photo = try #require(tab.visible.first)
        let reader: Task<Void, Never>
        if route == "preview" {
            reader = try #require(workspace.openPhotosInPreview([photo], lease: tab.lease, application: fixture.root) { urls, _, _ in
                #expect(urls == [photo.primary.url])
                await gate.wait()
            })
        } else {
            let selection = PrintSelection(lease: tab.lease, captures: [photo], prefersPairedJPEG: false)
            reader = Task {
                do {
                    _ = try await workspace.withPrintSources(selection) { photos in
                        #expect(photos.map(\.file) == [photo.primary])
                        await gate.wait()
                        return fixture.root
                    }
                } catch { Issue.record(error) }
            }
        }
        try await gate.waitUntilEntered()
        let rename = try #require(workspace.renamePhotoInline(photo, stem: "New", in: tab))
        #expect(workspace.displayFilename(for: photo) == "New.NEF")
        let command = try #require(workspace.metadataSaves.fileCommands.values.first { $0.access == .journal })
        #expect(command.files.count == 1)
        #expect(FileManager.default.fileExists(atPath: photo.primary.url.path))
        gate.release()
        await reader.value
        await rename.value
        await workspace.transferTask?.value
        #expect(FileManager.default.fileExists(atPath: fixture.photos.appending(path: "New.NEF").path))
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
    }

    @Test func duplicateAndRatingReplayTheRestoredSidecarAcrossMultipleCycles() async throws {
        let fixture = try TrashFixture(names: ["A.NEF"])
        defer { fixture.remove() }
        let sidecar = fixture.photos.appending(path: "A.xmp")
        _ = try await fixture.workspace.metadata.apply(.init(rating: .set(1)), to: sidecar, expected: .missing)
        let baseline = try Data(contentsOf: sidecar)
        let (workspace, tab) = await fixture.open()
        let original = try #require(tab.captures.first)
        tab.selection = [original.id]
        workspace.reviewCommandAction(.duplicatePhotos, surfaceMode: .grid).perform()
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        let duplicate = try #require(tab.captures.first { $0.id != original.id })
        let copy = duplicate.sidecar
        try #require(try Data(contentsOf: copy) == baseline)
        tab.choose(duplicate.id, extending: false, toggling: false)
        let rating = try #require(workspace.rate(4, surfaceMode: .grid))
        await rating.value
        let rated = try Data(contentsOf: copy)
        try #require(try await workspace.metadata.read(copy).metadata.rating == 4)

        func replay(_ direction: ReviewHistoryDirection) async throws {
            let action = try #require(workspace.reviewUndoHistory.next(direction))
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            await tab.scanTask?.value
            let problem = workspace.jobOutcomes.first?.message
            try #require(workspace.reviewUndoHistory.next(direction == .undo ? .redo : .undo)?.id == action.id,
                         "\(direction.name) \(action.name) failed. \(problem ?? "No status recorded.")")
        }
        for permissions in [0o640, 0o600] {
            try await replay(.undo)
            try #require(try Data(contentsOf: copy) == baseline)
            try await replay(.undo)
            try #require(!FileManager.default.fileExists(atPath: copy.path))
            try #require(!FileManager.default.fileExists(atPath: duplicate.primary.url.path))
            try await replay(.redo)
            try #require(try Data(contentsOf: copy) == baseline)
            #expect(try Data(contentsOf: duplicate.primary.url) == Data("A.NEF".utf8))
            for url in [duplicate.primary.url, copy] {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            }
            try await replay(.redo)
            #expect(try Data(contentsOf: copy) == rated)
            #expect(try Data(contentsOf: original.primary.url) == Data("A.NEF".utf8))
            #expect(try Data(contentsOf: sidecar) == baseline)
        }
    }

    @Test func partialCompanionFailureReportsCountSurvivingPathAndRecoversReservations() async throws {
        let fixture = try TrashFixture(names: ["Pair.NEF", "Pair.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.captures.first)
        tab.choose(pair.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        let tagged = try #require(tab.byID[pair.id])
        // Match the worker's actual companion order.
        let images = tagged.files.filter { $0.kind.isImage }
        try #require(images.count == 2)
        let moved = images[0].url
        let remaining = images[1].url
        let worker = try #require(workspace.operations)
        let trash = fixture.root
        workspace.requestPhotoTrash([tagged], in: tab, window: .contactSheet) { captures, root, identity in
            try await worker.movePhotosToTrash(captures, under: root, expectedRoot: identity) { file in
                let destination = trash.appending(path: file.lastPathComponent)
                try FileManager.default.moveItem(at: file, to: destination)
                // A change to the next file must stop the worker before submission.
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: remaining.path)
                return destination
            }
        }
        #expect(tab.visible.isEmpty)
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value

        #expect(!FileManager.default.fileExists(atPath: moved.path))
        #expect(FileManager.default.fileExists(atPath: remaining.path))
        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.phase == .failed)
        #expect(outcome.message?.contains("Moved 1 of 3 files to the Trash.") == true)
        #expect(outcome.message?.contains("1 failed, 1 unattempted.") == true)
        #expect(outcome.message?.contains(remaining.path) == true)
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: outcome.id))
        #expect(log.entries.first { $0.step == "Move to Trash · failed" }?.affectedPath == remaining.path)
        #expect(log.entries.first { $0.step == "Move to Trash · unattempted" }?.affectedPath == tagged.sidecar.path)
        #expect(workspace.pendingTrashCaptureIDs.isEmpty)
        #expect(workspace.trashingPhotoIDs.isEmpty)

        let survivor = try #require(tab.captures.first)
        #expect(tab.visible == [survivor])
        #expect(survivor.filename == remaining.lastPathComponent)
        #expect(workspace.marksStore.entry(for: survivor.id).isTagged)
        #expect(workspace.canMovePhotosToTrash([survivor], in: tab))
    }

    @Test(arguments: [1, 2], [false, true])
    func stoppedUndoTrashKeepsMarksOnlyForRestoredPhotos(_ count: Int, sameStem: Bool) async throws {
        let names = sameStem ? ["Frame.tif", "Frame.NEF"] : ["First.JPG", "Second.JPG"]
        let fixture = try TrashFixture(names: names)
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let worker = try #require(workspace.operations)
        let photos = try names.map { name in try #require(tab.captures.first { $0.filename == name }) }
        let marks = [LocalMark(label: .blue, usesStemID: !sameStem), LocalMark(picked: true, label: .green, usesStemID: true)]
        for (photo, mark) in zip(photos, marks) { workspace.marksStore.setLocalMark(mark, for: photo.id) }
        workspace.requestPhotoTrash(photos, in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        while let scan = tab.scanTask { await scan.value }
        let action = try #require(workspace.reviewUndoHistory.next(.undo))
        guard case .locations(let locations) = action.effect else { Issue.record("Missing Trash receipts"); return }
        try #require(locations.count == 2)
        let stopAt = locations[count - 1].original
        let generation = workspace.reviewUndoHistory.generation
        let undo = Task {
            try await workspace.replayLocations(locations, using: worker, action: action, jobID: UUID()) { receipt in
                if receipt.original == stopAt { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await undo.value
            Issue.record("The stop was not reported.")
        } catch let failure as LocationReplayFailure {
            #expect(failure.stopped)
            #expect(failure.verified.count == count)
        }
        workspace.reviewUndoHistory.complete(action, direction: .undo, started: generation)
        func checkRestored(_ restored: Int) throws {
            var expected: [String: LocalMark] = [:]
            for (index, photo) in photos.enumerated() {
                #expect(FileManager.default.fileExists(atPath: photo.primary.url.path) == (index < restored))
                guard index < restored else { continue }
                let current = try #require(try PhotoLibrary.currentCapture(containing: photo.primary.url))
                var mark = marks[index]
                mark.usesStemID = !current.usesFilenameID
                expected[current.id] = mark
            }
            #expect(workspace.marksStore.localSnapshot == expected)
        }
        try checkRestored(count)
        for direction in [ReviewHistoryDirection.redo, .undo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            while let scan = tab.scanTask { await scan.value }
            try checkRestored(direction == .undo ? count : 0)
        }
        if count < locations.count {
            _ = try await worker.reverseLocations(Array(locations.dropFirst(count))) { _ in }
        }
    }

    @Test func undoAndRedoTrashRestoreOnlyTheLocalMarksThatMoved() async throws {
        let fixture = try TrashFixture(names: ["Marked.JPG", "Other.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let marked = try #require(tab.captures.first { $0.filename == "Marked.JPG" })
        let other = try #require(tab.captures.first { $0.filename == "Other.JPG" })
        let mark = LocalMark(picked: true, label: .green)
        workspace.marksStore.setLocalMark(mark, for: marked.id)
        workspace.requestPhotoTrash([marked], in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        #expect(workspace.marksStore.entry(for: marked.id).localMark == nil)
        workspace.marksStore.setLocalMark(LocalMark(label: .blue), for: other.id)
        for direction in [ReviewHistoryDirection.undo, .redo, .undo] {
            workspace.runReviewHistory(direction)
            await workspace.reviewUndoTask?.value
            await tab.scanTask?.value
            #expect(FileManager.default.fileExists(atPath: marked.primary.url.path) == (direction == .undo))
            #expect(workspace.marksStore.entry(for: marked.id).localMark == (direction == .undo ? mark : nil))
            #expect(workspace.marksStore.entry(for: other.id).localMark?.label == .blue)
        }
    }

    @Test func replacementAtTrashedPathStartsUntagged() async throws {
        let fixture = try TrashFixture(names: ["DSC0001.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        let selected = try #require(tab.captures.first)
        tab.choose(selected.id, extending: false, toggling: false)
        workspace.setPickedForSelection(true, surfaceMode: .grid)
        await workspace.metadataSaves.drainWrites()
        try #require(workspace.marksStore.entry(for: selected.id).isTagged)
        let tagged = try #require(tab.byID[selected.id])
        workspace.marksStore.setRating(4, for: selected.id)
        workspace.marksStore.setPortableLabel("Red", for: selected.id)
        workspace.knownLabelIDs.insert(selected.id)
        workspace.requestPhotoTrash([tagged], in: tab, window: .contactSheet)
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        try #require(workspace.displayedJobStatus?.phase == .done)
        try #require(tab.captures.isEmpty)
        #expect(workspace.marksStore.entry(for: selected.id).rating == nil)
        #expect(workspace.marksStore.entry(for: selected.id).portableLabel == nil)
        #expect(!workspace.knownLabelIDs.contains(selected.id))
        try Data("unreviewed replacement".utf8).write(to: selected.primary.url, options: .atomic)
        workspace.scan(tab)
        await tab.scanTask?.value
        let replacement = try #require(tab.captures.first)
        try #require(replacement != selected)
        tab.scope = .picks
        workspace.changeFilters()
        #expect(!workspace.marksStore.entry(for: replacement.id).isTagged)
        #expect(tab.visible.isEmpty)
    }

    private final class PublishGate: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<(armCount: Int, calls: Int)>(initialState: (0, 0))
        private let semaphore = DispatchSemaphore(value: 0)

        func arm(pauses: Int) {
            state.withLock {
                $0.armCount = pauses
                $0.calls = 0
            }
        }

        @Sendable func pause() throws {
            let shouldWait = state.withLock { value -> Bool in
                guard value.armCount > 0 else { return false }
                value.calls += 1
                return value.calls <= value.armCount
            }
            if shouldWait, semaphore.wait(timeout: .now() + .seconds(10)) != .success {
                throw CocoaError(.userCancelled)
            }
        }

        func waitUntilEntered() async throws {
            for _ in 0..<200 {
                if state.withLock({ $0.calls > 0 }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for publish gate.")
        }

        func resumeAll() {
            state.withLock { $0.armCount = 0 }
            semaphore.signal()
            semaphore.signal()
        }
    }

    @MainActor
    private final class AsyncTrashGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var released = false

        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilEntered() async throws {
            for _ in 0..<200 where continuation == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(continuation != nil)
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private struct TrashFixture {
        let root: URL
        let photos: URL
        let defaultsSuite: String
        let workspace: Workspace

        init(names: [String], metadataWriter: XMPStore = XMPStore()) throws {
            root = testTemporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            defaultsSuite = testDefaultsDomain("FrameReviewTrashTests." + root.lastPathComponent)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for name in names {
                try Data(name.utf8).write(to: photos.appending(path: name))
            }
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            workspace = testWorkspace(
                supportDirectory: root.appending(path: "Support"),
                folderAccess: FolderAccess(defaults: defaults),
                metadataWriter: metadataWriter
            )
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        }

        func open() async -> (Workspace, ReviewTab) {
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            return (workspace, tab)
        }

        func remove() {
            if let tab = workspace.activeTab { workspace.close(tab) }
            UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
