import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp
@testable import FrameReviewCore

@MainActor
struct MetadataBackgroundWritesTests {
    private func queuedSaves(_ workspace: Workspace) -> [String] {
        workspace.jobStatuses(includingBriefMetadataJobs: true).compactMap {
            $0.isQueued && $0.workflow == .saveMetadata && $0.phase == .running ? $0.message : nil
        }
    }

    @Test(arguments: [true, false])
    func ratingAndColorShortcutsKeepBothMarksOnTheOriginalPhoto(ratingFirst: Bool) async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            workspace.preferences.autoAdvance = false
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            if ratingFirst { workspace.rate(4, surfaceMode: .grid) }
            else { workspace.setLabel(.red, surfaceMode: .grid) }
            try await waitUntil { gate.calls == 1 }
            if ratingFirst { workspace.setLabel(.red, surfaceMode: .grid) }
            else { workspace.rate(4, surfaceMode: .grid) }
            tab.choose(frames[1].id, extending: false, toggling: false)

            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            let sidecar = try await workspace.metadata.read(frame.sidecar)
            let embedded = try await workspace.metadata.readEmbedded(frame.raster!.url)
            #expect(sidecar.metadata.label == "Red")
            #expect(sidecar.metadata.rating == 4)
            #expect(embedded.label == "Red")
            #expect(embedded.rating == 4)
            #expect(tab.focus == frames[1].id)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
        }
    }

    @Test func undoRestoresEachAcceptedCorrectionThenTheOriginalGroup() async throws {
        try await withSidecarFrames(count: 2, writer: XMPStore()) { workspace, tab, frames in
            let first = frames[0]
            tab.choose(first.id, extending: false, toggling: false)
            tab.selection = Set(frames.map(\.id))
            let batch = try #require(workspace.rate(2, surfaceMode: .grid))
            let selection = try #require(workspace.reviewUndoHistory.next(.undo))

            // Submit both corrections on this actor turn, before the first writer can start.
            tab.selection = [first.id]
            _ = try #require(workspace.rate(5, surfaceMode: .grid))
            #expect(workspace.reviewUndoHistory.next(.undo) !== selection)
            _ = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            _ = try #require(workspace.setLabel(.blue, surfaceMode: .grid))
            await batch.value
            await workspace.metadataSaves.drainWrites()
            #expect(!workspace.metadataSaves.hasWork)
            #expect(try await workspace.metadata.read(first.sidecar).metadata.label == "Blue")
            #expect(try await workspace.metadata.read(first.sidecar).metadata.rating == 5)
            #expect(try await workspace.metadata.read(frames[1].sidecar).metadata.rating == 2)

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(first.sidecar).metadata.label == "Red")
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(first.sidecar).metadata.label == nil)
            #expect(try await workspace.metadata.read(first.sidecar).metadata.rating == 5)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(first.sidecar).metadata.rating == 2)
            #expect(workspace.reviewUndoHistory.next(.undo) === selection)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        }
    }

    @Test func failedQueuedLabelKeepsTheSelectionRatingAndItsUndoReceipt() async throws {
        // Both group members can publish independently. Fail the subsequent label.
        let gate = EmbeddingGate(pauses: 0, failingCalls: [3])
        try await withSidecarFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let first = frames[0]
            tab.choose(first.id, extending: false, toggling: false)
            tab.selection = Set(frames.map(\.id))
            let batch = try #require(workspace.rate(4, surfaceMode: .grid))
            let ratings = try #require(workspace.reviewUndoHistory.next(.undo))
            tab.selection = [first.id]
            _ = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            let label = try #require(workspace.reviewUndoHistory.next(.undo))
            try #require(label !== ratings)
            let command = try #require(workspace.metadataSaves.acceptedEdits.last)
            await batch.value
            await workspace.metadataSaves.drainWrites()

            #expect(gate.calls == 3)
            #expect(command.result?.jobID == label.id && label.settled)
            #expect(command.result?.isSuccessful == false)
            #expect(command.result?.outcomes.first?.files.map(\.outcome) == [.failed])
            #expect(workspace.metadataErrors[first.id] != nil)
            #expect(workspace.reviewUndoHistory.next(.undo) === ratings)
            for frame in frames {
                let saved = try await workspace.metadata.read(frame.sidecar).metadata
                #expect(saved.rating == 4 && saved.label == nil)
            }

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            #expect(workspace.reviewUndoHistory.next(.redo) === ratings)
            workspace.runReviewHistory(.redo)
            await workspace.reviewUndoTask?.value
            for frame in frames {
                let saved = try await workspace.metadata.read(frame.sidecar).metadata
                #expect(saved.rating == 4 && saved.label == nil)
            }
        }
    }

    @Test func labelCorrectionsKeepTheLastColorAndAPendingPreviewRatingAdvancesOnlyOnce() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            workspace.preferences.autoAdvance = true
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.setLabel(.red, surfaceMode: .preview)
            try await waitUntil { gate.calls == 1 }
            workspace.setLabel(.blue, surfaceMode: .preview)
            workspace.setLabel(.orange, surfaceMode: .preview)
            workspace.rate(4, surfaceMode: .preview)
            #expect(tab.focus == frames[1].id)

            tab.choose(frame.id, extending: false, toggling: false)
            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            let sidecar = try await workspace.metadata.read(frame.sidecar)
            let embedded = try await workspace.metadata.readEmbedded(frame.raster!.url)
            #expect(sidecar.metadata.label == "Orange")
            #expect(sidecar.metadata.rating == 4)
            #expect(embedded.label == "Orange")
            #expect(embedded.rating == 4)
            #expect(tab.focus == frame.id)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
        }
    }

    @Test func disconnectBetweenQueuedMarksKeepsVerifiedMetadataAndReportsTheUnwrittenRating() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            workspace.preferences.autoAdvance = true
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.rate(2, surfaceMode: .grid)
            let initialWrite = try #require(workspace.metadataSaves.write(for: frame.id))
            await initialWrite.value

            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            let labelWrite = try #require(workspace.setLabel(.red, surfaceMode: .preview))
            try await waitUntil { gate.calls == 1 }
            workspace.rate(4, surfaceMode: .preview)
            #expect(workspace.marksStore.entry(for: frame.id).displayedRating == 4)
            #expect(tab.focus == frames[1].id)

            tab.markDriveDisconnected()
            gate.resume()
            await labelWrite.value
            await workspace.metadataSaves.drainWrites()

            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.label == "Red")
            #expect(saved.metadata.rating == 2)
            #expect(workspace.reviewLabels[frame.id]?.portable == "Red")
            #expect(workspace.ratings[frame.id] == 2)
            #expect(workspace.marksStore.entry(for: frame.id).queuedRating == nil)
            let reason = "The photo’s drive is disconnected."
            #expect(workspace.metadataErrors[frame.id] == reason)
            #expect(workspace.jobOutcomes.contains {
                $0.destination == frame.sidecar.path && $0.phase == .needsAttention && $0.message == reason
            })
        }
    }

    @Test func waitingBatchOrdersOverlappingEditsWithoutHoldingAnIndependentPhoto() async throws {
        try await withFrames(count: 3, writer: XMPStore()) { workspace, tab, photos in
            workspace.preferences.metadataWriteMode = .sidecar
            let read = PhotoFileSelection([photos[0]], lease: tab.lease)
            workspace.acceptFileCommand(read)
            defer { workspace.finishFileCommand(read) }
            let batch = try #require(workspace.registerReviewMark(.rating(2), for: Array(photos.prefix(2)), in: tab, mode: .grid))
            let correction = try #require(workspace.registerReviewMark(.rating(5), for: [photos[1]], in: tab, mode: .grid))
            let independent = try #require(workspace.registerReviewMark(.rating(4), for: [photos[2]], in: tab, mode: .grid))
            #expect(workspace.marksStore.entry(for: photos[1].id).displayedRating == 5)
            try await waitUntil { !workspace.marksStore.isWriting(photos[2].id) }
            await independent.value
            #expect(try await workspace.metadata.read(photos[2].sidecar).metadata.rating == 4)
            for photo in photos.prefix(2) {
                #expect(workspace.marksStore.isWriting(photo.id))
                #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            }
            workspace.finishFileCommand(read)
            await batch.value
            await correction.value
            #expect(try await workspace.metadata.read(photos[0].sidecar).metadata.rating == 2)
            #expect(try await workspace.metadata.read(photos[1].sidecar).metadata.rating == 5)
        }
    }

    @Test func queuedCommandsVerifyInAcceptanceOrderEvenForDifferentPhotos() async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let reader = XMPStore()
            let first = try #require(workspace.registerReviewMark(.rating(3), for: Array(frames.prefix(2)), in: tab, mode: .grid))
            try await waitUntil { gate.calls == 1 }
            let last = frames[2]
            let next = try #require(workspace.registerReviewMark(.rating(5), for: [last], in: tab, mode: .grid))
            #expect(workspace.marksStore.entry(for: last.id).queuedRating == 5)
            #expect(queuedSaves(workspace) == [last.filename])
            gate.resume()
            try await waitUntil { gate.calls == 2 }
            #expect(!FileManager.default.fileExists(atPath: last.sidecar.path))
            gate.resume()
            await first.value
            try await waitUntil { gate.calls == 3 }
            for photo in frames.prefix(2) {
                #expect(try await reader.readEmbedded(photo.raster!.url).rating == 3)
            }
            gate.resume()
            await next.value
            #expect(queuedSaves(workspace).isEmpty)
            #expect(try await reader.readEmbedded(last.raster!.url).rating == 5)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await reader.readEmbedded(last.raster!.url).rating == nil)
            for photo in frames.prefix(2) {
                #expect(try await reader.readEmbedded(photo.raster!.url).rating == 3)
            }
        }
    }

    @Test func ratingDisplaysImmediatelyAndWaitsForTheWholeTemplateToVerify() async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withFrames(count: 18, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let interactive = frames[17]
            tab.selection = Set(frames.prefix(17).map(\.id))
            tab.focus = frames[0].id
            let batch = try workspace.startBatchTemplate(CaptionTemplate(caption: "Batch caption"))
            try await waitUntil { gate.calls == 1 }
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            #expect(workspace.deliveryHandoffBlock(for: frames[0]) != nil)
            #expect(batch.verified == 0)
            let saved = try await workspace.metadata.read(frames[0].sidecar)
            #expect(saved.metadata.caption == "Batch caption")
            // A provisional sidecar must not appear as a committed edit in the inspector.
            let current = try #require(tab.byID[frames[0].id])
            #expect(workspace.inspectorDraft(for: current)?.value.caption != "Batch caption")

            tab.choose(interactive.id, extending: false, toggling: false)
            workspace.rate(4, surfaceMode: .grid)
            #expect(workspace.marksStore.entry(for: interactive.id).displayedRating == 4)
            #expect(queuedSaves(workspace) == [interactive.filename])
            #expect(!FileManager.default.fileExists(atPath: interactive.sidecar.path))
            #expect(batch.verified == 0)
            gate.resume()
            try await waitUntil { gate.calls == 2 }
            #expect(batch.verified == 1)
            #expect(!FileManager.default.fileExists(atPath: interactive.sidecar.path))
            gate.resume()
            try await waitUntil { gate.calls == 3 }
            #expect(batch.verified == 2)
            #expect(!FileManager.default.fileExists(atPath: interactive.sidecar.path))
            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            #expect(batch.verified == 17)
            #expect(try await workspace.metadata.readEmbedded(interactive.raster!.url).rating == 4)
            #expect(workspace.metadataPending.isEmpty)
            #expect(gate.calls == 18)
            #expect(try await workspace.metadata.readEmbedded(frames[16].raster!.url).caption == "Batch caption")
        }
    }

    @Test func stopFinishesOnlyTheCurrentCaptureAndKeepsOneUndoReceipt() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.selection = Set(frames.map(\.id))
            var alerts = 0
            workspace.reviewActivity.failureSound = { alerts += 1 }
            let execution = try workspace.startBatchTemplate(CaptionTemplate(caption: "Delivery"))
            try await waitUntil { gate.calls == 1 }
            workspace.stopJob(execution.jobStatus)
            #expect(execution.jobStatus.phase == .stopping && !execution.jobStatus.canStop)
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            #expect(execution.result?.outcomes.map(\.status) == [.saved, .unwritten, .unwritten])
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            #expect(gate.calls == 1 && alerts == 0)
            #expect(try await workspace.metadata.readEmbedded(frames[0].raster!.url).caption == "Delivery")
            #expect(frames.dropFirst().allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            #expect(try await workspace.metadata.readEmbedded(frames[0].raster!.url).caption == nil)
        }
    }

    @Test func batchFailureRetainsVerifiedChangesAndStopsAtTheFirstFailedImage() async throws {
        let gate = EmbeddingGate(pauses: 0, failingCalls: [2])
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let originalBytes = try frames.map { try Data(contentsOf: $0.raster!.url) }
            tab.selection = Set(frames.map(\.id))
            let batch = try workspace.startBatchTemplate(CaptionTemplate(caption: "Batch caption"))
            await batch.waitForCompletion()
            let result = try #require(batch.result)
            #expect(result.outcomes.map(\.status) == [.saved, .partial, .unwritten])
            #expect(result.outcomes[1].status.title == "Partially Saved")
            #expect(result.outcomes.map { $0.files.map(\.outcome) } == [
                [.verified, .verified], [.verified, .failed], [.unattempted, .unattempted]
            ])
            #expect(result.outcomes.flatMap { $0.files.map(\.url) } == frames.flatMap { [$0.sidecar, $0.raster!.url] })
            #expect(gate.calls == 2)
            for (index, frame) in frames.enumerated() {
                #expect((try Data(contentsOf: frame.raster!.url) == originalBytes[index]) == (index != 0))
                #expect(FileManager.default.fileExists(atPath: frame.sidecar.path) == (index < 2))
                if index < 2 {
                    #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "Batch caption")
                }
            }
            let failed = try #require(tab.byID[frames[1].id])
            let retry = try #require(workspace.metadataSaves.pendingEmbeddings[batch.jobID])
            #expect(retry.captureID == failed.id)
            #expect(retry.remaining.map(\.image) == [failed.raster!])
            let issues = workspace.marksStore.unresolvedFiles
            #expect(Set(issues.keys) == [failed.id])
            #expect(issues[failed.id]?.count == 1)
            #expect(issues[failed.id]?[failed.raster!.url]?.fields == [.common(.caption)])
            #expect(workspace.deliveryHandoffBlock(for: failed) != nil)
            #expect(result.outcomes[1].affectedFile == failed.raster!.url)
            let log = await workspace.jobLog.snapshot(matching: .init(jobID: batch.jobID, order: .oldestFirst))
            let files = log.entries.filter { $0.step.hasPrefix("Metadata · ") }
            #expect(files.map(\.step) == ["Metadata · done", "Metadata · done", "Metadata · done",
                                         "Metadata · failed", "Metadata · unattempted", "Metadata · unattempted"])
            #expect(files.compactMap(\.affectedPath) == frames.flatMap { [$0.sidecar.path, $0.raster!.url.path] })
            #expect(log.entries.count { $0.severity == .error } == 1)
            tab.choose(failed.id, extending: false, toggling: false)
            let request = try #require(workspace.embeddingRequest(in: .jpeg))
            let correction = try #require(workspace.embedMetadata(request))
            await correction.value
            let repaired = try #require(tab.byID[failed.id])
            #expect(try await workspace.metadata.readEmbedded(repaired.raster!.url).caption == "Batch caption")
            #expect(workspace.deliveryHandoffBlock(for: repaired) == nil)
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: frames[2].sidecar.path))
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecarAndJPEG, .jpeg])
    func batchLosingTheImageAfterExchangeReportsItsURLAndBlocksDependentWrites(_ policy: MetadataWritePolicy) async throws {
        let disconnect = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let writer = XMPStore(beforePublish: {}, afterExchange: {
            if let url = disconnect.withLock({ $0 }) { try? FileManager.default.removeItem(at: url) }
        })
        try await withFrames(count: 2, writer: writer) { workspace, tab, frames in
            let first = frames[0]
            let untouched = try Data(contentsOf: frames[1].raster!.url)
            disconnect.withLock { $0 = first.raster!.url }
            workspace.preferences.metadataWriteMode = policy
            tab.selection = Set(frames.map(\.id))
            let job = try workspace.startBatchTemplate(CaptionTemplate(caption: "Delivery"))
            await workspace.metadataSaves.drainWrites()

            let result = try #require(job.result)
            #expect(result.outcomes.map(\.status) == [.uncertain, .unwritten])
            #expect(result.outcomes.first?.affectedFile == first.raster!.url)
            #expect(workspace.metadataEmbeddingIssue(for: first, format: .jpeg)?.publicationUncertain == true)
            #expect(workspace.metadataSaves.worker.destinationBlock(for: first) {
                policy.requestsProjection(of: $0, in: first)
            } != nil)
            let log = await workspace.jobLog.snapshot(matching: .init(jobID: job.jobID))
            let issue = try #require(log.entries.first { $0.severity == .error })
            #expect(issue.affectedPath == first.raster!.url.path)
            #expect(issue.message.contains("1 uncertain"))
            #expect(log.entries.count { $0.step == "Metadata · uncertain" } == 1)
            #expect(log.entries.count { $0.step == "Metadata · done" } == (policy.writesSidecar ? 1 : 0))
            #expect(log.entries.count { $0.step == "Metadata · unattempted" } == (policy.writesSidecar ? 2 : 1))
            #expect(try Data(contentsOf: frames[1].raster!.url) == untouched)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            #expect(FileManager.default.fileExists(atPath: first.sidecar.path) == policy.writesSidecar)
        }
    }

    @Test func batchKeepsItsFilesAndDestinationsAfterClosingTheTab() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.selection = Set(frames.prefix(2).map(\.id))
            let job = try workspace.startBatchTemplate(CaptionTemplate(caption: "Original choice"))
            try await waitUntil { gate.calls == 1 }
            tab.choose(frames[2].id, extending: false, toggling: false)
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.close(tab)
            gate.resume()
            await workspace.metadataSaves.drainWrites()

            #expect(job.result?.outcomes.map(\.id) == frames.prefix(2).map(\.id))
            #expect(job.result?.isSuccessful == true)
            for capture in frames.prefix(2) {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Original choice")
                #expect(try await workspace.metadata.readEmbedded(capture.raster!.url).caption == "Original choice")
            }
            #expect(!FileManager.default.fileExists(atPath: frames[2].sidecar.path))
            #expect(try await workspace.metadata.readEmbedded(frames[2].raster!.url).caption == nil)
        }
    }

    @Test func independentLabelCannotRetryOrClearAFailedRating() async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: [1])
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.rate(3, surfaceMode: .grid)
            try await waitUntil { gate.calls == 1 }
            _ = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            gate.resume()
            await workspace.metadataSaves.write(for: frame.id)?.value
            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.rating == 3)
            #expect(saved.metadata.label == "Red")
            let embedded = try await workspace.metadata.readEmbedded(frame.raster!.url)
            #expect(embedded.label == "Red" && embedded.rating == nil)
            #expect(workspace.ratings[frame.id] == 3)
            #expect(workspace.marksStore.entry(for: frame.id).failedFields == [.rating])
            #expect(workspace.deliveryHandoffBlock(for: frame) != nil)
            let warning = try #require(workspace.reviewWarning(in: .contactSheet)?.text)
            #expect(warning.components(separatedBy: "\(MetadataReadOrder.Source.sidecar.title) saved.").count == 2)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
            #expect(gate.calls == 2)
        }
    }

    @Test func failedLegacyTagCheckpointBlocksRenameUntilExplicitRetry() async throws {
        try await withFrames(count: 2, writer: XMPStore()) { workspace, tab, frames in
            let support = tab.lease.url.deletingLastPathComponent().appending(path: "Support")
            let checkpoint = support.appending(path: "Workspace.json")
            try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: false)
            tab.selection = Set(frames.map(\.id))
            for frame in frames { workspace.marksStore.setLocalMark(LocalMark(picked: true), for: frame.id) }
            workspace.saveTagChanges()
            await workspace.writeTask?.value
            #expect(workspace.tagSaveIssue?.contains("Tags were not saved") == true)
            #expect(workspace.reviewWarning(in: .contactSheet)?.text == workspace.tagSaveIssue)
            #expect(frames.allSatisfy { workspace.marksStore.localSnapshot[$0.id]?.picked == true })
            #expect(!workspace.canRename)

            try FileManager.default.removeItem(at: checkpoint)
            workspace.saveWorkspace()
            #expect(workspace.writeTask == nil)
            #expect(!FileManager.default.fileExists(atPath: checkpoint.path))
            workspace.retryTagSave()
            await workspace.writeTask?.value
            #expect(workspace.tagSaveIssue == nil)
            #expect(workspace.reviewWarning(in: .contactSheet) == nil)
            let reopened = testWorkspace(supportDirectory: support)
            #expect(frames.allSatisfy { reopened.marksStore.localSnapshot[$0.id]?.picked == true })
        }
    }

    @Test func queuedRatingWaitsForBothDestinationsOfThePreviousEdit() async throws {
        let gate = EmbeddingGate(pauses: 2)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.choose(frames[0].id, extending: false, toggling: false)
            workspace.rate(1, surfaceMode: .grid)
            try await waitUntil { gate.calls == 1 }
            let second = frames[1]
            tab.choose(second.id, extending: false, toggling: false)
            workspace.rate(2, surfaceMode: .grid)
            #expect(workspace.marksStore.entry(for: second.id).displayedRating == 2)
            #expect(queuedSaves(workspace) == [second.filename])
            #expect(!FileManager.default.fileExists(atPath: second.sidecar.path))
            gate.resume()
            try await waitUntil { gate.calls == 2 }
            #expect(try await workspace.metadata.readEmbedded(frames[0].raster!.url).rating == 1)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 2)
            workspace.rate(5, surfaceMode: .grid)
            #expect(workspace.marksStore.entry(for: second.id).displayedRating == 5)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 2)
            #expect(gate.calls == 2)
            #expect(try await workspace.metadata.readEmbedded(second.raster!.url).rating == nil)
            #expect(workspace.metadataSaves.acceptedEdits.count == 2)

            gate.resumeAll()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            #expect(gate.calls == 3)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 5)
            #expect(try await workspace.metadata.readEmbedded(second.raster!.url).rating == 5)
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
        }
    }

    @Test func explicitEmbeddingOfCurrentSavedMetadataResolvesOlderIndependentEdits() async throws {
        let gate = EmbeddingGate(failingCalls: [1, 2])
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            tab.choose(capture.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(capture) { $0.caption = "Pending caption" }
            workspace.saveMetadata(capture)
            await workspace.metadataSaves.drainWrites()
            let caption = try #require(workspace.retryableInspectorWrite(for: capture))
            #expect(workspace.saveWouldRetry(caption))
            workspace.rate(5, surfaceMode: .grid)
            await workspace.metadataSaves.drainWrites()
            // The Log still identifies the failed image, but Save cannot replay the older XMP.
            #expect(workspace.metadataSaves.pendingEmbeddings[caption.id] != nil)
            #expect(!workspace.saveWouldRetry(caption))
            #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Pending caption")
            #expect(try await workspace.metadata.readEmbedded(capture.raster!.url).caption == nil)
            #expect(workspace.marksStore.entry(for: capture.id).failedFields == [.common(.caption), .rating])
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == false)
            let request = try #require(workspace.embeddingRequest(in: .jpeg))
            try await #require(workspace.embedMetadata(request)).value
            let embedded = try await workspace.metadata.readEmbedded(capture.raster!.url)
            #expect(embedded.caption == "Pending caption")
            #expect(embedded.rating == 5)
            #expect(!workspace.marksStore.hasFailedWrite(for: capture.id))
            #expect(workspace.retryableInspectorWrite(for: capture) == nil)
            #expect(gate.calls == 3)
        }
    }

    @Test func uncertainImagePublicationSuppressesRetryAdvice() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let photo = frames[0]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(photo) { $0.caption = "Pending caption" }
            workspace.saveMetadata(photo)
            await workspace.metadataSaves.drainWrites()
            let pending = try #require(workspace.retryableInspectorWrite(for: photo))
            let image = try #require(photo.raster)
            workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: photo.id, files: [(image.url, .uncertain)])
            #expect(workspace.retryableInspectorWrite(for: photo) == nil)
            #expect(!workspace.saveWouldRetry(pending))
            #expect(!workspace.metadataSaveAction(in: .grid).isEnabled)
        }
    }

    @Test func retryHasItsOwnResultAndKeepsTheOriginalEditAfterAnotherFailure() async throws {
        let gate = EmbeddingGate(failingCalls: [1, 2])
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            let image = try #require(capture.raster?.url)
            let before = try Data(contentsOf: image)
            tab.choose(capture.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(capture) { $0.caption = "Caption to retry" }
            workspace.saveMetadata(capture)
            let first = try #require(workspace.metadataSaves.acceptedEdits.first)
            await first.task?.value
            let partial = try #require(first.result?.outcomes.first)
            #expect(partial.files.map(\.outcome) == [.verified, .failed])
            let sidecar = try Data(contentsOf: capture.sidecar)
            #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Caption to retry")
            var ids = Set([first.id])
            for state in [OperationOutcome.failed, .verified] {
                let current = try #require(tab.byID[capture.id])
                workspace.saveMetadata(current)
                let retry = try #require(workspace.metadataSaves.acceptedEdits.first)
                await retry.task?.value
                let result = try #require(retry.result)
                #expect(result.jobID == retry.id)
                #expect(ids.insert(retry.id).inserted)
                #expect(result.isSuccessful == (state == .verified))
                #expect(result.outcomes.flatMap(\.files).map(\.url) == [image])
                #expect(result.outcomes.flatMap(\.files).map(\.outcome) == [state])
                #expect(try Data(contentsOf: capture.sidecar) == sidecar)
                if state == .failed {
                    #expect(try Data(contentsOf: image) == before)
                    #expect(workspace.retryableInspectorWrite(for: current) != nil)
                    #expect(workspace.deliveryHandoffBlock(for: current) != nil)
                }
            }
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            #expect(try await workspace.metadata.readEmbedded(image).caption == "Caption to retry")
            #expect(await workspace.prepareToQuit().value)
        }
    }

    @Test func failedCompanionSaveIsNeverRestoredAndANewSessionUsesTheSelectedReadOrder() async throws {
        let gate = EmbeddingGate(failingCalls: [1])
        try await withMetadataFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames, support in
            let capture = frames[0]
            let image = try #require(capture.raster?.url)
            tab.choose(capture.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(capture) { $0.caption = "Partial save" }
            workspace.saveMetadata(capture)
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.retryableInspectorWrite(for: capture) != nil)
            workspace.close(tab)
            var warning = ""
            let quit = await workspace.prepareToQuit { prompt in
                guard case .unsavedMetadata(let message) = prompt else { return false }
                warning = message
                return true
            }.value
            #expect(quit && warning.contains(image.lastPathComponent))
            #expect(gate.calls == 1)
            let store = XMPStore()
            let sidecar = try await store.read(capture.sidecar)
            #expect(sidecar.metadata.caption == "Partial save")
            #expect(try await store.readEmbedded(image).caption == nil)
            _ = try await store.apply(.init(caption: .set("Changed elsewhere")), to: capture.sidecar, expected: sidecar.version)
            let urls = [capture.sidecar, capture.primary.url, image]
            let before = try urls.map { try Data(contentsOf: $0) }
            let fresh = testWorkspace(supportDirectory: support)
            fresh.transferWorkflow.reservations = [:]
            fresh.preferences.metadataReadOrder = .sidecarJPEGRAW
            fresh.addTab(FolderLease(tab.lease.url))
            await fresh.activeTab?.scanTask?.value
            await fresh.focusedMetadataTask?.value
            let current = try #require(fresh.focusedCapture)
            #expect(fresh.drafts[current.id]?.value.caption == "Changed elsewhere")
            #expect(fresh.drafts[current.id]?.isDirty == false)
            #expect(!fresh.marksStore.hasFailedWrite(for: current.id))
            #expect(fresh.retryableInspectorWrite(for: current) == nil)
            #expect(await fresh.prepareToQuit().value)
            #expect(try urls.map { try Data(contentsOf: $0) } == before)
            for name in ["MetadataDrafts.json", "MetadataWrites", "BatchUndo"] {
                #expect(!FileManager.default.fileExists(atPath: support.appending(path: name).path))
            }
        }
    }

    @Test func anImageOnlyHeadlineLeavesTheInheritedCaptionInTheInspector() async throws {
        try await withMetadataFrames(count: 1, writer: XMPStore()) { workspace, tab, frames, _ in
            let capture = frames[0]
            let image = try #require(capture.raster?.url)
            tab.choose(capture.id, extending: false, toggling: false)
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(capture) { $0.caption = "Inherited from XMP" }
            workspace.saveMetadata(capture)
            await workspace.metadataSaves.drainWrites()
            let sidecar = try Data(contentsOf: capture.sidecar)
            workspace.preferences.metadataWriteMode = .jpeg
            let current = try #require(tab.byID[capture.id])
            workspace.updateMetadata(current) { $0.headline = "JPEG only" }
            workspace.saveMetadata(current)
            await workspace.metadataSaves.drainWrites()
            let saved = try #require(tab.byID[capture.id])
            let draft = try #require(workspace.inspectorDraft(for: saved))
            #expect(!draft.isDirty)
            #expect(draft.value.caption == "Inherited from XMP" && draft.value.headline == "JPEG only")
            #expect(try Data(contentsOf: capture.sidecar) == sidecar)
            let embedded = try await workspace.metadata.readEmbedded(image)
            #expect(embedded.caption == nil && embedded.headline == "JPEG only")
        }
    }

    @Test func colorClassCompletionPreservesDirtyDetailsLabelAndAdoptsCleanLabel() async throws {
        // 1. Dirty custom label while Color Class write is in flight.
        let customGate = EmbeddingGate(pauses: 1)
        try await withSidecarFrames(count: 1, writer: XMPStore(beforePublish: customGate.pause)) { workspace, tab, frames in
            defer { customGate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            let colorWrite = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            try await waitUntil { customGate.calls == 1 }

            workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.label = "Custom" }
            #expect(workspace.hasScheduledMetadataAutosave(for: frame))

            customGate.resume()
            await colorWrite.value
            #expect(workspace.drafts[frame.id]?.value.label == "Custom")
            #expect(workspace.drafts[frame.id]?.baseline.label == "Red")
            #expect(workspace.hasScheduledMetadataAutosave(for: frame))

            try await workspace.flushMetadataAutosaves(for: [frame])
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.label == "Custom")

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.label == "Red")

            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))
        }

        // 2. Clean label adopts Color Class while another dirty field stays dirty.
        let cleanGate = EmbeddingGate(pauses: 1)
        try await withSidecarFrames(count: 1, writer: XMPStore(beforePublish: cleanGate.pause)) { workspace, tab, frames in
            defer { cleanGate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            let colorWrite = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            try await waitUntil { cleanGate.calls == 1 }

            workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.caption = "Edited caption" }
            cleanGate.resume()
            await colorWrite.value

            #expect(workspace.drafts[frame.id]?.value.label == "Red")
            #expect(workspace.drafts[frame.id]?.baseline.label == "Red")
            #expect(workspace.drafts[frame.id]?.value.caption == "Edited caption")

            try await workspace.flushMetadataAutosaves(for: [frame])
            let saved = try await workspace.metadata.read(frame.sidecar).metadata
            #expect(saved.label == "Red")
            #expect(saved.caption == "Edited caption")
        }

        // 3. Explicit clear made while Color Class write is in flight stays dirty and clears via autosave.
        let clearGate = EmbeddingGate(pauses: 1)
        try await withSidecarFrames(count: 1, initialLabel: "Blue",
                                    writer: XMPStore(beforePublish: clearGate.pause)) { workspace, tab, frames in
            defer { clearGate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            #expect(workspace.drafts[frame.id]?.value.label == "Blue")

            let colorWrite = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            try await waitUntil { clearGate.calls == 1 }

            workspace.updateInspectorMetadata(frame, in: tab, surfaceMode: .grid) { $0.label = nil }
            #expect(workspace.drafts[frame.id]?.isDirty == true)
            #expect(workspace.hasScheduledMetadataAutosave(for: frame))

            clearGate.resume()
            await colorWrite.value
            #expect(workspace.drafts[frame.id]?.value.label == nil)
            #expect(workspace.drafts[frame.id]?.baseline.label == "Red")
            #expect(workspace.drafts[frame.id]?.isDirty == true)
            #expect(workspace.hasScheduledMetadataAutosave(for: frame))

            try await workspace.flushMetadataAutosaves(for: [frame])
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.label == nil)
        }
    }

    private func withSidecarFrames(
        count: Int, initialLabel: String? = nil, writer: XMPStore,
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        CGImageDestinationAddImage(encoder, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(encoder))
        for index in 0..<count {
            let photo = photos.appending(path: String(format: "%02d.jpg", index))
            try (data as Data).write(to: photo)
            if let initialLabel {
                let seeder = XMPStore()
                let sidecar = photo.deletingPathExtension().appendingPathExtension("xmp")
                let expected = try await seeder.read(sidecar).version
                _ = try await seeder.apply(XMPPatch(label: .set(initialLabel)), to: sidecar, expected: expected)
            }
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), metadataWriter: writer)
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(photos) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        let frames = tab.visible
        try #require(frames.count == count)
        try await test(workspace, tab, frames)
    }

    @Test func previewWaitsForTheAcceptedImageWriteAfterChangingPreferences() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, paired: false, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let photo = frames[0]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            let save = try #require(workspace.rate(4, surfaceMode: .grid))
            try await waitUntil { gate.calls == 1 }
            workspace.preferences.metadataWriteMode = .sidecar
            var opened: [URL] = []
            var ratingAtOpen: Int?
            let open = workspace.openPhotosInPreview([photo], lease: tab.lease, application: tab.lease.url) { urls, _, _ in
                opened = urls
                ratingAtOpen = try await workspace.metadata.readEmbedded(photo.primary.url).rating
            }
            await Task.yield()
            gate.resume()
            await save.value
            try await #require(open).value
            #expect(opened == [photo.primary.url])
            #expect(ratingAtOpen == 4)
        }
    }

    @Test func coldTagSurvivesImmediateNavigationAndDelivery() async throws {
        try await withFrames(count: 2, writer: XMPStore()) { workspace, tab, frames in
            tab.mode = .grid
            let first = frames[0]
            tab.choose(first.id, extending: false, toggling: false)
            workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).perform()
            #expect(workspace.needsDeliveryMetadataWait(for: [first]))
            #expect(workspace.marksStore.entry(for: first.id).displayedTag)
            workspace.moveFocus(by: 1, surfaceMode: .grid)
            let progress = workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.workflow == .saveMetadata }
            #expect(progress.map(\.message) == [first.filename])
            try await workspace.flushMetadataAutosaves(for: [first])
            #expect(!workspace.jobStatuses(includingBriefMetadataJobs: true).contains { $0.workflow == .saveMetadata })
            let reader = XMPStore()
            #expect(try await reader.read(first.sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
            #expect(try await reader.readEmbedded(first.raster!.url).iptc[.photoMechanicTag] == .text("True"))
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            #expect(tab.focus == frames[1].id)
        }
    }

    @Test func pendingCaptionAdmitsAllMarksAndPreservesCorrections() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.mode = .grid
            workspace.preferences.autoAdvance = false
            let first = frames[0]
            tab.choose(first.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Keep this caption" }
            workspace.finishMetadataAutosave(for: first.id)
            try await waitUntil { gate.calls == 1 }
            for command: ShortcutCommand in [.toggleTag, .rate4, .colorRed, .rate2, .toggleTag, .toggleTag] {
                let action = workspace.reviewCommandAction(command, surfaceMode: .grid)
                try #require(action.isEnabled)
                action.perform()
            }
            #expect(workspace.marksStore.entry(for: first.id).displayedRating == 2)
            #expect(workspace.marksStore.entry(for: first.id).displayedLabel == "Red")
            tab.choose(frames[1].id, extending: false, toggling: false)
            workspace.rate(3, surfaceMode: .grid)
            #expect(workspace.marksStore.entry(for: frames[1].id).displayedRating == 3)
            #expect(queuedSaves(workspace).last == frames[1].filename)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            let reader = XMPStore()
            for saved in [try await reader.read(first.sidecar).metadata, try await reader.readEmbedded(first.raster!.url)] {
                #expect(saved.caption == "Keep this caption")
                #expect(saved.rating == 2)
                #expect(saved.label == "Red")
                #expect(saved.iptc[.photoMechanicTag] == .text("True"))
            }
            #expect(try await reader.read(frames[1].sidecar).metadata.rating == 3)
            #expect(try await reader.readEmbedded(frames[1].raster!.url).rating == 3)
            #expect(workspace.marksStore.entry(for: first.id).error == nil)
        }
    }

    @Test func captionBetweenTwoPendingMarksSavesInOrderAndKeepsItsUndoStep() async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let photo = frames[0]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.rate(3, surfaceMode: .grid)
            try await waitUntil { gate.calls == 1 }
            let current = try #require(tab.byID[photo.id])
            workspace.updateInspectorMetadata(current, in: tab, surfaceMode: .grid) { $0.caption = "Second" }
            workspace.setLabel(.blue, surfaceMode: .grid)
            #expect(workspace.marksStore.entry(for: photo.id).displayedLabel == "Blue")
            #expect(queuedSaves(workspace).count == 2)
            let reader = XMPStore()
            gate.resume()
            try await waitUntil { gate.calls == 2 }
            let caption = try await reader.read(photo.sidecar).metadata
            #expect(caption.caption == "Second" && caption.rating == 3 && caption.label == nil)
            gate.resume()
            try await waitUntil { gate.calls == 3 }
            let labeled = try await reader.read(photo.sidecar).metadata
            #expect(labeled.caption == "Second" && labeled.rating == 3 && labeled.label == "Blue")
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await reader.readEmbedded(photo.raster!.url) == caption)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            let restored = try await reader.readEmbedded(photo.raster!.url)
            #expect(restored.caption == nil && restored.rating == 3 && restored.label == nil)
        }
    }

    @Test func acceptedTemplateCannotBeOvertakenWhileItsInputsArePrepared() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.selection = Set(frames.prefix(2).map(\.id))
            let batch = try workspace.startBatchTemplate(CaptionTemplate(caption: "Earlier"))
            tab.choose(frames[2].id, extending: false, toggling: false)
            let mark = try #require(workspace.rate(5, surfaceMode: .grid))
            #expect(workspace.metadataSaves.acceptedEdits.first?.id == batch.jobID)
            #expect(workspace.marksStore.entry(for: frames[2].id).displayedRating == 5)
            try await waitUntil { gate.calls == 1 }
            #expect(!FileManager.default.fileExists(atPath: frames[2].sidecar.path))
            gate.resume()
            await mark.value
            #expect(batch.verified == 2)
            #expect(try await workspace.metadata.readEmbedded(frames[1].raster!.url).caption == "Earlier")
            #expect(try await workspace.metadata.readEmbedded(frames[2].raster!.url).rating == 5)
        }
    }

    @Test func rapidCorrectionsPublishEachSidecarAndImageInOrder() async throws {
        let gate = EmbeddingGate(pauses: 5)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let photo = frames[0]
            tab.choose(photo.id, extending: false, toggling: false)
            workspace.rate(1, surfaceMode: .grid)
            workspace.rate(2, surfaceMode: .grid)
            workspace.setLabel(.red, surfaceMode: .grid)
            workspace.rate(3, surfaceMode: .grid)
            workspace.setLabel(.blue, surfaceMode: .grid)
            let reader = XMPStore()
            let expected: [(Int?, String?)] = [(nil, nil), (1, nil), (2, nil), (2, "Red"), (3, "Red"), (3, "Blue")]
            for index in 1...5 {
                try await waitUntil { gate.calls == index }
                let sidecar = try await reader.read(photo.sidecar).metadata
                let image = try await reader.readEmbedded(photo.raster!.url)
                #expect(sidecar.rating == expected[index].0 && sidecar.label == expected[index].1)
                #expect(image.rating == expected[index - 1].0 && image.label == expected[index - 1].1)
                #expect(workspace.marksStore.entry(for: photo.id).displayedRating == 3)
                #expect(workspace.marksStore.entry(for: photo.id).displayedLabel == "Blue")
                gate.resume()
            }
            await workspace.metadataSaves.drainWrites()
            let final = try await reader.readEmbedded(photo.raster!.url)
            #expect(final.rating == 3 && final.label == "Blue")
            #expect(gate.calls == 5)
        }
    }

    @Test func singleCorrectionFollowsAnInterveningGroupRating() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.mode = .grid
            workspace.preferences.autoAdvance = false
            let first = frames[0]
            tab.choose(first.id, extending: false, toggling: false)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Original caption" }
            workspace.finishMetadataAutosave(for: first.id)
            try await waitUntil { gate.calls == 1 }

            _ = try #require(workspace.rate(4, surfaceMode: .grid))
            tab.selection = Set(frames.map(\.id))
            _ = try #require(workspace.rate(5, surfaceMode: .grid))
            tab.selection = [first.id]
            _ = try #require(workspace.rate(2, surfaceMode: .grid))
            #expect(workspace.marksStore.entry(for: first.id).displayedRating == 2)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            let progress = workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.workflow == .saveMetadata }
            #expect(progress.contains { $0.isQueued && $0.message == "2 photos" })
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            let reader = XMPStore()
            for (index, expected) in [2, 5].enumerated() {
                let photo = frames[index]
                let sidecar = try await reader.read(photo.sidecar).metadata
                let image = try await reader.readEmbedded(photo.raster!.url)
                #expect(sidecar.rating == expected)
                #expect(image.rating == expected)
                #expect(workspace.marksStore.entry(for: photo.id).displayedRating == expected)
                #expect(workspace.marksStore.entry(for: photo.id).error == nil)
            }
            #expect(try await reader.read(first.sidecar).metadata.caption == "Original caption")
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await reader.read(first.sidecar).metadata.rating == 5)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try await reader.read(first.sidecar).metadata.rating == 4)
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
        }
    }

    @Test func coldDoubleToggleAndRatingUseTheSamePhoto() async throws {
        try await withFrames(count: 2, writer: XMPStore()) { workspace, tab, frames in
            tab.mode = .grid
            tab.choose(frames[0].id, extending: false, toggling: false)
            for command: ShortcutCommand in [.toggleTag, .rate4, .toggleTag] {
                workspace.reviewCommandAction(command, surfaceMode: .grid).perform()
            }
            workspace.moveFocus(by: 1, surfaceMode: .grid)
            await workspace.metadataSaves.drainWrites()
            let saved = try await workspace.metadata.read(frames[0].sidecar).metadata
            #expect(saved.iptc[.photoMechanicTag] == .text("False"))
            #expect(saved.rating == 4)
            #expect(!workspace.metadataSaves.hasWork)
        }
    }

    @Test func aFailedMultiPhotoRatingKeepsOneHistoryStepAndOneResultForEachDestination() async throws {
        let gate = EmbeddingGate(pauses: 1, failingCalls: [2])
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let before = try frames.map { try Data(contentsOf: $0.raster!.url) }
            var sounds = 0
            workspace.reviewActivity.failureSound = { sounds += 1 }
            workspace.selectAll()
            let task = try #require(workspace.rate(4, surfaceMode: .grid))
            let id = try #require(workspace.metadataSaves.acceptedEdits.first?.id)
            try await waitUntil { gate.calls == 1 }
            #expect(frames.allSatisfy { workspace.marksStore.entry(for: $0.id).displayedRating == 4 })
            tab.choose(frames[2].id, extending: false, toggling: false)
            workspace.preferences.metadataWriteMode = .sidecar
            gate.resume()
            await task.value
            #expect(gate.calls == 2)
            #expect(tab.selection == [frames[2].id])
            #expect(try await workspace.metadata.readEmbedded(frames[0].raster!.url).rating == 4)
            #expect(try await workspace.metadata.read(frames[1].sidecar).metadata.rating == 4)
            #expect(try Data(contentsOf: frames[1].raster!.url) == before[1])
            #expect(!FileManager.default.fileExists(atPath: frames[2].sidecar.path))
            #expect(sounds == 1)
            await workspace.jobLog.flush()
            let rows = await workspace.jobLog.snapshot(matching: .init(jobID: id, order: .oldestFirst)).entries
            #expect(rows.filter { $0.severity == .error }.map(\.step) == ["Failed"])
            let details = rows.filter { $0.step.hasPrefix("Metadata · ") }
            #expect(details.compactMap(\.affectedPath) == frames.flatMap { [$0.sidecar.path, $0.raster!.url.path] })
            #expect(details.map(\.step) == ["done", "done", "done", "failed", "unattempted", "unattempted"]
                .map { "Metadata · " + $0 })
            #expect(!workspace.metadataSaves.hasWork)
            #expect(workspace.reviewUndoHistory.next(.undo)?.id == id)
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(try frames.map { try Data(contentsOf: $0.raster!.url) } == before)
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(sounds == 1)
        }
    }

    private func withFrames(
        count: Int, paired: Bool = true, writer: XMPStore,
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        try await withMetadataFrames(count: count, paired: paired, writer: writer) { workspace, tab, photos, _ in
            try await test(workspace, tab, photos)
        }
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await predicate()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await predicate())
    }
}

@MainActor
func withMetadataFrames(
    count: Int, paired: Bool = true, writer: XMPStore,
    sidecars: XMPStore = XMPStore(), clock: ReviewDebounceClock = .continuous,
    _ test: (Workspace, ReviewTab, [PhotoCapture], URL) async throws -> Void
) async throws {
    let root = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = NSMutableData()
    let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    let context = try #require(CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    CGImageDestinationAddImage(encoder, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(encoder))
    for index in 0..<count {
        let image = photos.appending(path: String(format: "%02d.jpg", index))
        try (data as Data).write(to: image)
        if paired { try Data([1]).write(to: image.deletingPathExtension().appendingPathExtension("ARW")) }
    }

    let support = root.appending(path: "Support")
    let workspace = testWorkspace(supportDirectory: support, metadataClock: clock,
                                  metadataWriter: sidecars, embeddingMetadataWriter: writer)
    workspace.preferences.metadataWriteMode = .sidecarAndJPEG
    workspace.transferWorkflow.reservations = [:]
    let tab = ReviewTab(lease: FolderLease(photos))
    workspace.folderTabs.append(tab)
    workspace.folderTabs.activate(tab.id)
    tab.isLoading = false
    for try await scan in PhotoLibrary.scan(photos) where scan.isComplete {
        tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
    }
    let frames = tab.visible
    try #require(frames.allSatisfy { $0.isPair == paired && $0.raster != nil })
    try #require(frames.count == count)
    try await test(workspace, tab, frames, support)
}

final class EmbeddingGate: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let release = DispatchSemaphore(value: 0)
    let pauses: Int
    private let failingCalls: Set<Int>

    init(pauses: Int = 0, failingCalls: Set<Int> = []) {
        self.pauses = pauses
        self.failingCalls = failingCalls
    }
    var calls: Int { count.withLock { $0 } }

    func pause() throws {
        let call = count.withLock {
            $0 += 1
            return $0
        }
        if call <= pauses, release.wait(timeout: .now() + .seconds(10)) != .success {
            throw CocoaError(.userCancelled)
        }
        if failingCalls.contains(call) { throw CocoaError(.fileWriteOutOfSpace) }
    }

    @MainActor func wait(for call: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while calls < call, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(calls == call)
    }

    func resume() { release.signal() }
    func resumeAll() {
        for _ in 0..<pauses { resume() }
    }
}

extension MetadataBackgroundWritesTests {
    @Test(arguments: [false, true])
    func queuedColorSurvivesTabClose(closeTab: Bool) async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            let write = try #require(workspace.rate(4, surfaceMode: .grid))
            try await waitUntil { gate.calls == 1 }
            _ = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            if closeTab {
                workspace.close(tab)
                #expect(workspace.newTransferPlanBlock(for: [frame.sidecar]) != nil)
                #expect(workspace.newTransferPlanBlock(for: [frames[1].raster!.url]) == nil)
                #expect(workspace.folderMutationBlock(for: [frame.directory]) != nil)
                #expect(workspace.folderMetadataBlock(for: [frame.directory]) != nil)
            }
            gate.resume()
            await write.value
            await workspace.metadataSaves.drainWrites()
            let sidecar = try await workspace.metadata.read(frame.sidecar)
            let embedded = try await workspace.metadata.readEmbedded(frame.raster!.url)
            #expect(workspace.newTransferPlanBlock(for: [frame.sidecar]) == nil)
            #expect(workspace.metadataErrors[frame.id] == nil)
            #expect(sidecar.metadata.rating == 4 && embedded.rating == 4)
            #expect(sidecar.metadata.label == "Red" && embedded.label == "Red")
        }
    }

    @Test(arguments: ["unchanged", "replace", "delete", "close"])
    func embeddingUsesTheReviewedSidecar(_ action: String) async throws {
        try await withSidecarFrames(count: 2, initialLabel: "Red", writer: XMPStore()) { workspace, tab, frames in
            let frame = frames[0]
            let original = try Data(contentsOf: frame.primary.url)
            let alternate = frame.directory.appending(path: "alternate.xmp")
            let store = XMPStore()
            let version = try await store.read(alternate).version
            _ = try await store.apply(XMPPatch(label: .set("Blue"), caption: .set("Other photograph")), to: alternate, expected: version)
            let bytes = try Data(contentsOf: alternate)
            tab.choose(frame.id, extending: false, toggling: false)
            let request = try #require(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid))
            // The command must refuse a missing or mismatched source sidecar.
            if action == "replace" { try bytes.write(to: frame.sidecar, options: .atomic) }
            if action == "delete" { try FileManager.default.removeItem(at: frame.sidecar) }
            let write = try #require(workspace.embedMetadata(request))
            let jobID = try #require(workspace.metadataEmbeddingProgress?.jobID)
            if action == "close" { workspace.close(tab) }
            await write.value
            let embedded = try await workspace.metadata.readEmbedded(frame.primary.url)
            await workspace.jobLog.flush()
            let snapshot = await workspace.jobLog.snapshot(matching: .init(jobID: jobID, order: .oldestFirst))
            let outcome = try #require(snapshot.entries.last)
            let actual = try Data(contentsOf: frame.primary.url)
            let identical = actual == original
            if action == "unchanged" || action == "close" {
                #expect(embedded.label == "Red" && outcome.step == JobStatus.Phase.done.title)
                try #require(!identical && workspace.reviewUndoHistory.next(.undo) != nil)
                workspace.runReviewHistory(.undo)
                await workspace.reviewUndoTask?.value
                #expect(try Data(contentsOf: frame.primary.url) == original)
            } else {
                #expect(identical)
                #expect(outcome.step == JobStatus.Phase.failed.title)
                #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            }
        }
    }

    @Test(arguments: [true, false])
    func consecutiveEmbeddingsKeepTheirOrderAndTheirOwnStopButton(stopSecond: Bool) async throws {
        try await withSidecarFrames(count: 2, initialLabel: "Red", writer: XMPStore()) { workspace, tab, frames in
            let secondBefore = try Data(contentsOf: frames[1].primary.url)
            for frame in frames {
                tab.choose(frame.id, extending: false, toggling: false)
                let request = try #require(workspace.embeddingRequest(in: .jpeg, surfaceMode: .grid))
                try #require(workspace.embedMetadata(request) != nil)
            }
            let jobs = workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.workflow == .embedMetadata }
            try #require(jobs.map(\.isQueued) == [false, true])
            if stopSecond { workspace.stopJob(jobs[1]) }
            await workspace.metadataSaves.drainWrites()
            #expect(try await workspace.metadata.readEmbedded(frames[0].primary.url).label == "Red")
            if stopSecond {
                #expect(try Data(contentsOf: frames[1].primary.url) == secondBefore)
                #expect(workspace.reviewUndoHistory.next(.undo)?.id == jobs[0].id)
            } else {
                #expect(try await workspace.metadata.readEmbedded(frames[1].primary.url).label == "Red")
                #expect(workspace.reviewUndoHistory.next(.undo)?.id == jobs[1].id)
            }
        }
    }

    @Test func ratingChangesOneFieldAndUndoRestoresThePreviousPacket() async throws {
        try await withSidecarFrames(count: 1, initialLabel: "Red", writer: XMPStore()) { w, tab, frames in
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            let store = XMPStore()
            let previous = try await store.read(frame.sidecar)
            _ = try await store.apply(XMPPatch(rating: .set(3), caption: .set("Keep this caption")),
                                      to: frame.sidecar, expected: previous.version)
            let packet = try Data(contentsOf: frame.sidecar)
            let write = try #require(w.rate(5, surfaceMode: .grid))
            await write.value
            let saved = try await store.read(frame.sidecar).metadata
            #expect(saved.rating == 5 && saved.label == "Red" && saved.caption == "Keep this caption")
            w.runReviewHistory(.undo)
            await w.reviewUndoTask?.value
            #expect(try Data(contentsOf: frame.sidecar) == packet)
        }
    }

    @Test func aBatchMarkKeepsItsExactPlanAfterPreflight() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withSidecarFrames(count: 2, initialLabel: "Red", writer: XMPStore(beforePublish: gate.pause)) { w, tab, frames in
            defer { gate.resumeAll() }
            await w.loadViewportReviewMarks(frames, in: tab)
            let write = try #require(w.registerReviewMark(.rating(4), for: frames, in: tab, mode: .grid))
            try await waitUntil { gate.calls == 1 }
            let external = XMPStore()
            let second = frames[1].sidecar
            let old = try await external.read(second)
            let outside = try await external.apply(XMPPatch(caption: .set("After preflight")), to: second, expected: old.version)
            gate.resume()
            await write.value
            #expect(try await external.read(frames[0].sidecar).metadata.rating == 4)
            #expect(try await external.read(second) == outside)
            #expect(w.metadataErrors[frames[1].id] != nil)
        }
    }

    @Test func marksLeaveAnUnfinishedCaptionForItsOwnSave() async throws {
        try await withSidecarFrames(count: 1, initialLabel: "Red", writer: XMPStore()) { w, tab, frames in
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            w.loadFocusedMetadata()
            await w.focusedMetadataTask?.value
            w.updateMetadata(frame) { $0.caption = "Local caption" }
            let original = try #require(w.drafts[frame.id]?.snapshot)
            let external = XMPStore()
            _ = try await external.apply(XMPPatch(label: .set("Blue"), caption: .set("Outside caption")),
                                         to: frame.sidecar, expected: original.version)
            let write = try #require(w.rate(4, surfaceMode: .grid))
            try #require(w.setLabel(.green, surfaceMode: .grid) != nil)
            await write.value
            await w.metadataSaves.drainWrites()
            let saved = try await external.read(frame.sidecar)
            #expect(saved.metadata.rating == 4)
            #expect(saved.metadata.label == "Green")
            #expect(saved.metadata.caption == "Outside caption")
            #expect(w.metadataErrors[frame.id] == nil)

            let current = try #require(tab.byID[frame.id])
            w.saveMetadata(current)
            await w.metadataSaves.write(for: frame.id)?.value
            #expect(try await external.read(frame.sidecar) == saved)
            #expect(w.drafts[frame.id]?.value.caption == "Local caption")
            #expect(w.drafts[frame.id]?.isDirty == true)
            #expect(w.metadataErrors[frame.id] != nil)
        }
    }
}
