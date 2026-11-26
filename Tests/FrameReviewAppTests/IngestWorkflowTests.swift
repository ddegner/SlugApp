import Dispatch
import Foundation
import os
import Testing
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct IngestWorkflowTests {
    @Test func defaultIngestFolderSurvivesAOneOffDestinationAndRelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let alternate = try fixture.folder("One Off")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        let defaultLease = workspace.access.authorize(fixture.destination)
        draft.primary = defaultLease
        workspace.setDefaultIngestDestination(from: draft)
        #expect(workspace.defaultIngestDestinationPath == defaultLease.url.path)

        let alternateLease = workspace.access.authorize(alternate)
        draft.primary = alternateLease
        draft.ingestOptions.primaryPath = alternateLease.url.path
        draft.ingestOptions.completion = .closed
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(workspace.previewTransfer(draft))).value
        await (try #require(workspace.commitTransfer(draft))).value
        await workspace.transferTask?.value
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        #expect(workspace.saved.ingestOptions?.primaryPath == alternateLease.url.path)
        #expect(workspace.manualIngestDefaults.primaryPath == defaultLease.url.path)
        #expect(FileManager.default.fileExists(atPath: alternate.appending(path: "Frame.JPG").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appending(path: "Frame.JPG").path))

        let (reopened, _) = try await fixture.open()
        reopened.beginIngest()
        #expect(reopened.dialog?.primary?.url.path == defaultLease.url.path)
        #expect(reopened.manualIngestDefaults.completion == .closed)
        reopened.clearDefaultIngestDestination()
        #expect(reopened.manualIngestDefaults.primaryPath == alternateLease.url.path)
        if let flush = reopened.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func coalescedProgressKeepsAllReleasesAndTheFirstVerifiedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("First.JPG", under: fixture.review, contents: "first")
        let second = try fixture.write("Second.JPG", under: fixture.review, contents: "second")
        let operations = try FileOperations(journalURL: fixture.destination.appending(path: "transfers.sqlite"))
        let job = try await operations.previewCopy(groups: [[first], [second]], primary: fixture.destination)
        let items = job.items
        let originalDirectory = fixture.destination.appending(path: "Earlier in plan")
        let firstVerifiedDirectory = fixture.destination.appending(path: "First to verify")
        let waiting = Set(items.map { CopyDestinations.captureID(for: $0.destination) })
        let mailbox = TransferProgressMailbox()
        for (completed, folder) in [(0, nil), (1, firstVerifiedDirectory), (2, originalDirectory)] as [(Int, URL?)] {
            let released = completed == 0 ? [] : [CopyDestinations.captureID(for: items[completed - 1].destination)]
            let updated = completed == 0 ? [] : [items[completed - 1]]
            mailbox.append(TransferProgressUpdate(
                jobID: job.id, primary: TransferFileProgress(completed: completed, total: 2),
                backup: TransferFileProgress(completed: 0, total: 0), completedCount: completed,
                failedCount: 0, totalCount: 2, verifiedPrimaryDirectory: folder,
                initialWaitingCaptureIDs: completed == 0 ? waiting : nil,
                releasedCaptureIDs: Set(released), updatedItems: updated
            ))
        }

        let batch = mailbox.take()
        #expect(batch.progress?.jobID == job.id)
        #expect(batch.progress?.completedCount == 2)
        #expect(batch.initialWaitingCaptureIDs == waiting)
        #expect(batch.releasedCaptureIDs == waiting)
        #expect(Set(batch.itemsByID.keys) == Set(items.map(\.id)))
        #expect(batch.firstVerifiedPrimaryDirectory == firstVerifiedDirectory)
        let drained = mailbox.take()
        #expect(drained.progress == nil)
        #expect(drained.initialWaitingCaptureIDs == nil)
        #expect(drained.releasedCaptureIDs.isEmpty)
        #expect(drained.itemsByID.isEmpty)
        #expect(drained.firstVerifiedPrimaryDirectory == nil)
    }

    @Test func dismissingIngestCancelsItsPreviewTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Unconfirmed", incremental: true)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let prepare = try #require(workspace.previewTransfer(draft))

        workspace.dialog = nil
        #expect(prepare.isCancelled)
        await prepare.value
        #expect(draft.ingestPreview == nil)
        #expect(!draft.preparing)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Unconfirmed").path))
    }

    @Test func namedIngestTemplateIsFrozenAtReviewAndUnavailableNamesBlockPlanning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let photo = try fixture.write("Frame.JPG", under: card, contents: "photo")
        let (workspace, _) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.saved.template = CaptionTemplate(caption: "Current template")
        let named = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Reviewed ingest"), named: "Desk")
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }

        var options = IngestOptions(metadata: .saved, captionTemplateID: UUID(), completion: .closed)
        workspace.setIngestOptions(options, in: draft)
        #expect(workspace.previewTransfer(draft) == nil)
        #expect(draft.error == CaptionTemplateLibraryError.missing.localizedDescription)
        #expect(draft.ingestPreview == nil)

        options.captionTemplateID = named.id
        workspace.setIngestOptions(options, in: draft)
        workspace.saveIngestPreset("Delivery", from: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        _ = try workspace.renameNamedCaptionTemplate(named.id, to: "Renamed desk")
        _ = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Later ingest"), named: "Renamed desk")
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest review unavailable"))
        #expect(draft.previewCaptionTemplateName == "Desk")
        #expect(workspace.saved.ingestPresets?.first?.options.captionTemplateID == named.id)

        try workspace.deleteNamedCaptionTemplate(named.id)
        let committing = try #require(workspace.commitTransfer(draft))
        await committing.value
        await workspace.transferTask?.value
        let sidecar = try await workspace.metadata.read(preview.primary.appending(path: "Frame.xmp"))
        #expect(sidecar.metadata.caption == "Reviewed ingest")
        #expect(try Data(contentsOf: preview.primary.appending(path: "Frame.JPG")) == Data(contentsOf: photo))
        #expect(!FileManager.default.fileExists(atPath: card.appending(path: "Frame.xmp").path))
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func firstVerifiedOpensScannedNestedFolderWhileLaterCaptureIsHeld() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.JPG", under: card, contents: "first capture")
        _ = try fixture.write("DCIM/100MEDIA/Alpha.xmp", under: card, contents: Self.sourceXMP)
        _ = try fixture.write("DCIM/200MEDIA/Zulu.JPG", under: card, contents: "later capture")
        let waiting = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let (workspace, originalTab) = try await fixture.open(transferFault: { item, checkpoint in
            guard item.role == .primary, item.source.lastPathComponent == "Zulu.JPG", case .beforePublish = checkpoint
            else { return }
            waiting.withLock { $0 = true }
            guard release.wait(timeout: .now() + .seconds(15)) == .success else {
                throw FileOperationError.journal("The ingest test did not release the later capture.")
            }
        })
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(
            layout: .preserveHierarchy, separateSources: true, jobFolderPattern: "Assignment",
            completion: .firstVerified, openInBackground: true
        )
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Ingest preview unavailable"))
        let firstFolder = preview.primary.appending(path: "Assignment/Card/DCIM/100MEDIA", directoryHint: .isDirectory)
        let firstPhoto = firstFolder.appending(path: "Alpha.JPG")
        let laterPhoto = preview.primary.appending(path: "Assignment/Card/DCIM/200MEDIA/Zulu.JPG")
        #expect(preview.items.first?.destination.path == firstPhoto.path)
        #expect(preview.items.last?.destination.path == laterPhoto.path)

        let commit = try #require(workspace.commitTransfer(draft))
        await commit.value
        let transfer = try #require(workspace.transferTask)
        let folderPath = firstFolder.standardizedFileURL.path
        let photoPath = firstPhoto.standardizedFileURL.path
        let inspection: Result<Void, any Error>
        do {
            defer { release.signal() }
            do {
                func openedPhoto() -> Bool {
                    waiting.withLock { $0 } && workspace.tabs.contains { tab in
                        tab.lease.url.path == folderPath
                            && tab.captures.contains { $0.primary.url.standardizedFileURL.path == photoPath }
                    }
                }
                let deadline = ContinuousClock.now + .seconds(5)
                while !openedPhoto(), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(openedPhoto(), Comment(rawValue:
                    "Hold reached \(waiting.withLock { $0 }). Paths \(workspace.tabs.map { $0.lease.url.path }). Verified \(workspace.liveTransferProgress?.primary.completed ?? -1)."
                ))
                let openedTab = try #require(workspace.tabs.first { $0.lease.url.path == folderPath })
                let capture = try #require(openedTab.captures.first)
                #expect(capture.primary.url.standardizedFileURL.path == photoPath)
                #expect(Set(capture.files.map(\.url.lastPathComponent)) == ["Alpha.JPG", "Alpha.xmp"])
                #expect(workspace.activeID == originalTab.id)
                #expect(workspace.runningTransfer)
                #expect(!FileManager.default.fileExists(atPath: laterPhoto.path))
                #expect(workspace.liveTransferProgress?.completedCount == 2)
                #expect(workspace.transferBlock(for: capture) == nil)
                let laterID = CopyDestinations.captureID(for: laterPhoto)
                let jobID = try #require(workspace.currentJob?.id)
                #expect(workspace.transferReservations?[jobID]?.captureIDs.contains(laterID) == true)
                inspection = .success(())
            } catch {
                inspection = .failure(error)
            }
        }
        await transfer.value
        await workspace.historyTask?.value
        try inspection.get()
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try String(contentsOf: laterPhoto, encoding: .utf8) == "later capture")
    }

    @Test func separateSourcesWithEqualNamesPreserveHierarchyAndApplyJobTemplateInBackground() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let left = try fixture.folder("Left/Card")
        let right = try fixture.folder("Right/Card")
        let firstImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: left, contents: "left photo")
        let sidecar = try fixture.write("DCIM/100MEDIA/Frame.xmp", under: left, contents: Self.sourceXMP)
        let secondImage = try fixture.write("DCIM/100MEDIA/Frame.JPG", under: right, contents: "right photo")
        _ = try fixture.write("Already Reviewing.JPG", under: fixture.review, contents: "review frame")
        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        var template = CaptionTemplate(caption: "Ingested for the editor", headline: "Assignment", iptc: [
            .locationCreated: .set(.records([IPTCRecord(fields: [.locationCity: .text("Boston")])]))
        ])
        template.setAction(.clear, for: .keywords)
        draft.ingestOptions = IngestOptions(
            layout: .preserveHierarchy, separateSources: true,
            jobFolderPattern: "{job}_{sequence}", jobName: "Assignment", jobSequence: 7,
            filenamePattern: "{original}_{sequence}", sequenceStart: 1,
            metadata: .job,
            jobTemplate: template,
            completion: .firstVerified, openInBackground: true
        )
        workspace.addIngestFolders([FolderLease(left), FolderLease(right)], to: draft)
        for task in draft.ingestScans.values { await task.value }

        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Preview unavailable"))
        let outputs = preview.items.map(\.destination)
        let photos = outputs.filter { $0.pathExtension.lowercased() == "jpg" }
        let xmp = outputs.filter { $0.pathExtension.lowercased() == "xmp" }
        #expect(photos.count == 2)
        #expect(xmp.count == 2)
        let root = preview.primary.appending(path: "Assignment_007", directoryHint: .isDirectory)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(Set(photos.map(\.lastPathComponent)) == ["Frame_0001.JPG", "Frame_0002.JPG"])
        let tails = photos.map { Array($0.pathComponents.suffix(4)) }
        #expect(Set(tails.compactMap(\.first)).count == 2)
        for tail in tails {
            #expect(Array(tail.dropFirst().dropLast()) == ["DCIM", "100MEDIA"])
            #expect(tail.first?.hasPrefix("Card") == true)
        }

        let commit = try #require(workspace.commitTransfer(draft))
        await commit.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        let job = try #require(workspace.history.first)
        #expect(job.isComplete)
        #expect(job.items.count == 4)
        #expect(job.items.allSatisfy { $0.verifiedSHA256 != nil })
        #expect(workspace.activeID == originalTab.id)
        #expect(workspace.tabs.contains { $0.id != originalTab.id && $0.lease.url.path.hasPrefix(root.path + "/") })
        let copiedPhotographs = try photos.map { try String(contentsOf: $0, encoding: .utf8) }
        #expect(Set(copiedPhotographs) == ["left photo", "right photo"])

        let metadata = XMPStore()
        var carriedExistingRating = false
        for destination in xmp {
            let copied = try await metadata.read(destination)
            #expect(copied.metadata.caption == "Ingested for the editor")
            #expect(copied.metadata.headline == "Assignment")
            #expect(copied.hasExplicitKeywords)
            #expect(copied.metadata.keywords.isEmpty)
            #expect(copied.metadata.iptc[.locationCreated] == .records([IPTCRecord(fields: [.locationCity: .text("Boston")])]))
            if copied.metadata.rating == 4 {
                carriedExistingRating = true
                #expect(copied.metadata.label == "Blue")
            }
        }
        #expect(carriedExistingRating)
        #expect(try String(contentsOf: firstImage, encoding: .utf8) == "left photo")
        #expect(try String(contentsOf: secondImage, encoding: .utf8) == "right photo")
        #expect(try String(contentsOf: sidecar, encoding: .utf8) == Self.sourceXMP)
        #expect(!FileManager.default.fileExists(atPath: secondImage.deletingPathExtension().appendingPathExtension("xmp").path))
        #expect(workspace.saved.ingestOptions?.jobSequence == 8)
        #expect(workspace.saved.ingestOptions?.primaryPath == draft.primary?.url.path)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
    }

    @Test func fileAndLockFiltersKeepCompanionsAndCancelLeavesNoOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let card = try fixture.folder("Card")
        let lockedRaw = try fixture.write("Locked.NEF", under: card, contents: "locked raw")
        let lockedJPEG = try fixture.write("Locked.JPG", under: card, contents: "locked JPEG")
        for name in ["Locked.xmp", "Locked.acr", "Locked.WAV", "Open.JPG", "Open.NEF", "Open.xmp", "Open.acr", "Open.WAV"] {
            _ = try fixture.write(name, under: card, contents: name)
        }
        for locked in [lockedRaw, lockedJPEG] {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: locked.path)
        }

        let (workspace, originalTab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Delivery", fileFilter: .rawOnly, lockFilter: .locked)
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for task in draft.ingestScans.values { await task.value }

        let rawPlanning = try #require(workspace.previewTransfer(draft))
        await rawPlanning.value
        let rawPlan = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Raw preview unavailable"))
        #expect(Set(rawPlan.items.map(\.source.lastPathComponent)) == ["Locked.NEF", "Locked.xmp", "Locked.acr", "Locked.WAV"])

        draft.ingestOptions.fileFilter = .nonRAWOnly
        draft.ingestOptions.lockFilter = .unlocked
        draft.invalidatePlan()
        let rasterPlanning = try #require(workspace.previewTransfer(draft))
        await rasterPlanning.value
        let rasterPlan = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Raster preview unavailable"))
        #expect(Set(rasterPlan.items.map(\.source.lastPathComponent)) == ["Open.JPG", "Open.xmp", "Open.WAV"])

        workspace.dialog = nil
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        #expect(workspace.transferTask == nil)
        #expect(workspace.activeID == originalTab.id)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appending(path: "Delivery").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try String(contentsOf: lockedRaw, encoding: .utf8) == "locked raw")
    }

    @Test func selectionSourceIncludesOnlyVisibleSelectedCaptures() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Retain.JPG", under: fixture.review, contents: "visible")
        _ = try fixture.write("Retain.xmp", under: fixture.review, contents: Self.sourceXMP)
        _ = try fixture.write("Hide.JPG", under: fixture.review, contents: "hidden")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.tabs.forEach(workspace.close) }
        workspace.selectAll()
        workspace.setFilenameQuery("Retain", in: tab)
        #expect(tab.selection.count == 2)
        #expect(workspace.currentSelection.map(\.filename) == ["Retain.JPG"])

        workspace.beginIngest()
        let draft = try #require(workspace.dialog)
        draft.primary = FolderLease(fixture.destination)
        workspace.addIngestSelection(to: draft)
        let planning = try #require(workspace.previewTransfer(draft))
        await planning.value
        let preview = try #require(draft.ingestPreview, Comment(rawValue: draft.error ?? "Selection preview unavailable"))
        #expect(preview.captureCount == 1)
        #expect(Set(preview.items.map(\.source.lastPathComponent)) == ["Retain.JPG", "Retain.xmp"])
        #expect(tab.selection.count == 2)
        workspace.dialog = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    private static let sourceXMP = """
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/" xmp:Rating="4" xmp:Label="Blue">
          <dc:subject><rdf:Bag><rdf:li>from card</rdf:li></rdf:Bag></dc:subject>
        </rdf:Description>
      </rdf:RDF>
    </x:xmpmeta>
    """

    private struct Fixture {
        let root: URL
        let destination: URL
        let review: URL
        let support: URL
        let preferences: String

        init() throws {
            let id = UUID().uuidString
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-ingest-workflow-" + id, directoryHint: .isDirectory)
            destination = root.appending(path: "Destination", directoryHint: .isDirectory)
            review = root.appending(path: "Review", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            preferences = "FrameReviewIngestWorkflowTests." + id
            for directory in [destination, review] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func folder(_ name: String) throws -> URL {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func write(_ path: String, under source: URL, contents: String) throws -> URL {
            let file = source.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
            return file
        }

        @MainActor
        func open(transferFault: @escaping FileOperations.FaultInjection = { _, _ in }) async throws -> (Workspace, ReviewTab) {
            let defaults = try #require(UserDefaults(suiteName: preferences))
            let workspace = Workspace(
                supportDirectory: support, transferFault: transferFault, folderAccess: FolderAccess(defaults: defaults)
            )
            let tab = ReviewTab(lease: FolderLease(review))
            workspace.tabs = [tab]
            workspace.activeID = tab.id
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            return (workspace, tab)
        }

        func remove() {
            UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
