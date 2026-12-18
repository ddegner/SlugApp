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
            let embedded = try await workspace.metadata.readEmbedded(frame.primary.url)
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
            #expect(workspace.metadataSaves.pendingMarks.isEmpty)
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
        let gate = EmbeddingGate(pauses: 0, failingCall: 3)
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
            await batch.value
            await workspace.metadataSaves.drainWrites()

            #expect(gate.calls == 3)
            #expect(label.writeFailed && label.settled)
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
            let embedded = try await workspace.metadata.readEmbedded(frame.primary.url)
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
            let initialWrite = try #require(workspace.metadataSaves.writes[frame.id])
            await initialWrite.value

            workspace.preferences.metadataWriteMode = .sidecarAndJPEG
            let labelWrite = try #require(workspace.setLabel(.red, surfaceMode: .preview))
            try await waitUntil { gate.calls == 1 }
            workspace.rate(4, surfaceMode: .preview)
            #expect(workspace.ratings[frame.id] == 4)
            #expect(tab.focus == frames[1].id)

            tab.markDriveDisconnected()
            gate.resume()
            await labelWrite.value

            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.label == "Red")
            #expect(saved.metadata.rating == 2)
            #expect(workspace.portableLabels[frame.id] == "Red")
            #expect(workspace.ratings[frame.id] == 2)
            #expect(workspace.requestedRating(for: frame.id) == nil)
            let reason = "The photo’s drive is disconnected."
            #expect(workspace.metadataErrors[frame.id] == reason)
            #expect(workspace.jobOutcomes.contains {
                $0.destination == frame.sidecar.path && $0.phase == .needsAttention && $0.message == reason
            })
        }
    }

    @Test func batchWaitsForTheCurrentCaptureWhileIndependentInteractiveWritesStayResponsive() async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withFrames(count: 18, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let interactive = frames[17]
            tab.selection = Set(frames.prefix(17).map(\.id))
            tab.focus = frames[0].id
            let batch = try await workspace.startBatchTemplate(CaptionTemplate(caption: "Batch caption"))
            try await waitUntil { gate.calls == 1 }
            #expect(!FileManager.default.fileExists(atPath: frames[1].sidecar.path))
            #expect(workspace.handoffBlock(for: frames[0]) != nil)
            #expect(batch.verified == 0)
            let saved = try await workspace.metadata.read(frames[0].sidecar)
            #expect(saved.metadata.caption == "Batch caption")
            // A provisional sidecar must not appear as a committed edit in the inspector.
            let current = try #require(tab.byID[frames[0].id])
            #expect(workspace.inspectorDraft(for: current)?.value.caption != "Batch caption")

            tab.choose(interactive.id, extending: false, toggling: false)
            workspace.rate(4, surfaceMode: .grid)
            try await waitUntil { workspace.metadataSaves.pendingMarks[interactive.id]?.embeddingID != nil }
            try await waitUntil { gate.calls == 2 }
            #expect(try await workspace.metadata.read(interactive.sidecar).metadata.rating == 4)
            #expect(batch.verified == 0)
            gate.resume()
            gate.resume()
            try await waitUntil { gate.calls == 3 }
            await workspace.metadataSaves.writes[interactive.id]?.value
            #expect(try await workspace.metadata.readEmbedded(interactive.primary.url).rating == 4)
            #expect(try await workspace.metadata.readEmbedded(frames[1].primary.url).caption == nil)
            gate.resume()

            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            #expect(batch.verified == 17)
            #expect(workspace.metadataPending.isEmpty)
            #expect(gate.calls == 18)
            #expect(try await workspace.metadata.readEmbedded(frames[16].primary.url).caption == "Batch caption")
        }
    }

    @Test func stopFinishesOnlyTheCurrentCaptureAndKeepsOneUndoReceipt() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.selection = Set(frames.map(\.id))
            var alerts = 0
            workspace.reviewActivity.failureSound = { alerts += 1 }
            let execution = try await workspace.startBatchTemplate(CaptionTemplate(caption: "Delivery"))
            try await waitUntil { gate.calls == 1 }
            workspace.stopJob(execution.jobStatus)
            #expect(execution.jobStatus.phase == .stopping && !execution.jobStatus.canStop)
            gate.resume()
            await workspace.metadataSaves.drainWrites()
            #expect(execution.result?.outcomes.map(\.status) == [.saved, .unwritten, .unwritten])
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            #expect(gate.calls == 1 && alerts == 0)
            #expect(try await workspace.metadata.readEmbedded(frames[0].primary.url).caption == "Delivery")
            #expect(frames.dropFirst().allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(frames.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
            #expect(try await workspace.metadata.readEmbedded(frames[0].primary.url).caption == nil)
        }
    }

    @Test func batchFailureRetainsVerifiedChangesAndStopsAtTheFirstFailedImage() async throws {
        let gate = EmbeddingGate(pauses: 0, failingCall: 2)
        try await withFrames(count: 3, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let originalBytes = try frames.map { try Data(contentsOf: $0.primary.url) }
            tab.selection = Set(frames.map(\.id))
            let batch = try await workspace.startBatchTemplate(CaptionTemplate(caption: "Batch caption"))
            await workspace.metadataSaves.writes[batch.jobID.uuidString]?.value
            let result = try #require(batch.result)
            #expect(result.outcomes.map(\.status) == [.saved, .partial, .unwritten])
            #expect(result.retryableIDs.isEmpty)
            #expect(gate.calls == 2)
            for (index, frame) in frames.enumerated() {
                #expect((try Data(contentsOf: frame.primary.url) == originalBytes[index]) == (index != 0))
                #expect(FileManager.default.fileExists(atPath: frame.sidecar.path) == (index < 2))
                if index < 2 {
                    #expect(try await workspace.metadata.read(frame.sidecar).metadata.caption == "Batch caption")
                }
            }
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).isEmpty)
        }
    }

    @Test func embeddingFailureStopsTheQueuedMarkAndKeepsTheVerifiedRating() async throws {
        let gate = EmbeddingGate(pauses: 1, failingCall: 1)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            workspace.rate(3, surfaceMode: .grid)
            try await waitUntil { gate.calls == 1 }
            _ = try #require(workspace.setLabel(.red, surfaceMode: .grid))
            gate.resume()
            await workspace.metadataSaves.writes[frame.id]?.value
            let saved = try await workspace.metadata.read(frame.sidecar)
            #expect(saved.metadata.rating == 3)
            #expect(saved.metadata.label == nil)
            #expect(workspace.ratings[frame.id] == 3)
            #expect(workspace.metadataErrors[frame.id]?.contains("queued mark was not saved") == true)
            let warning = try #require(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning)
            #expect(warning.contains("queued mark was not saved"))
            #expect(warning.components(separatedBy: "XMP sidecar saved.").count == 2)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
            #expect(gate.calls == 1)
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
            #expect(frames.allSatisfy { workspace.marksStore.localSnapshot[$0.id]?.picked == true })
            #expect(!workspace.canRename)

            try FileManager.default.removeItem(at: checkpoint)
            workspace.saveWorkspace()
            #expect(workspace.writeTask == nil)
            #expect(!FileManager.default.fileExists(atPath: checkpoint.path))
            workspace.retryTagSave()
            await workspace.writeTask?.value
            #expect(workspace.tagSaveIssue == nil)
            let reopened = testWorkspace(supportDirectory: support)
            #expect(frames.allSatisfy { reopened.marksStore.localSnapshot[$0.id]?.picked == true })
        }
    }

    @Test func inspectingReceiptsHoldsWritesAndHandoffWithoutHidingThePhoto() async throws {
        try await withFrames(count: 1, writer: XMPStore()) { workspace, tab, frames in
            let frame = frames[0]
            tab.choose(frame.id, extending: false, toggling: false)
            let inspection = Task<Void, Never> {
                try? await Task.sleep(for: .seconds(30))
            }
            defer { inspection.cancel() }
            workspace.metadataSaves.beginRecovery(inspection, in: tab.id)
            #expect(tab.focused?.id == frame.id)
            #expect(!workspace.canWriteMetadata(for: frame, in: tab))
            #expect(workspace.handoffBlock(for: frame) == Workspace.metadataInspectionMessage)
            workspace.rate(3, surfaceMode: .grid)
            #expect(workspace.metadataSaves.writes[frame.id] == nil)
            #expect(!FileManager.default.fileExists(atPath: frame.sidecar.path))

            inspection.cancel()
            await inspection.value
            workspace.metadataSaves.endRecovery(in: tab.id)
            workspace.notice = nil
            workspace.rate(3, surfaceMode: .grid)
            try await #require(workspace.metadataSaves.writes[frame.id]).value
            #expect(try await workspace.metadata.read(frame.sidecar).metadata.rating == 3)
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
            // Hold both independent writers. The second edit to this same photo must
            // wait for its first edit to publish and verify both destinations.
            try await waitUntil { gate.calls == 2 }
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 2)
            workspace.rate(5, surfaceMode: .grid)
            #expect(workspace.requestedRating(for: second.id) == 5)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 2)
            #expect(gate.calls == 2)
            #expect(try await workspace.metadata.readEmbedded(second.primary.url).rating == nil)
            let records = try await workspace.metadataSaves.journal.records(in: tab.lease.url)
            #expect(records.filter { $0.captureID == second.id }.count == 1)
            #expect(records.allSatisfy { $0.supersededReceipts?.isEmpty != false })

            gate.resumeAll()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            #expect(gate.calls == 3)
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 5)
            #expect(try await workspace.metadata.readEmbedded(second.primary.url).rating == 5)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).isEmpty)
        }
    }

    @Test func recoveryInspectsInterruptedSavesWithoutPublishingAnyImage() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            for (index, capture) in frames.enumerated() {
                let plan = try await workspace.metadata.planCaptureWrite(
                    XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
                )
                let (_, pending) = try await workspace.commitCaptureMetadata(plan, for: capture, in: tab, lease: tab.lease)
                if index == 1 {
                    var uncertain = try #require(pending)
                    uncertain.uncertain.insert(capture.primary.url)
                    try workspace.metadataSaves.journal.save(uncertain)
                }
            }
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            let records = try await workspace.metadataSaves.journal.records(in: tab.lease.url)
            #expect(Set(records.map(\.captureID)) == Set(frames.map(\.id)))
            let uncertain = try #require(records.first { $0.captureID == frames[1].id })
            #expect(workspace.metadataSaves.pendingEmbeddings[uncertain.id]?.canRetry == false)
            #expect(gate.calls == 0)
            for capture in frames {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.rating == 3)
            }
            #expect(try await workspace.metadata.readEmbedded(frames[0].primary.url).rating == nil)
            #expect(try await workspace.metadata.readEmbedded(frames[1].primary.url).rating == nil)
            #expect(workspace.metadataEmbeddingIssue(for: frames[0], format: .jpeg) != nil)
            #expect(workspace.metadataEmbeddingIssue(for: frames[1], format: .jpeg)?.publicationUncertain == true)
            tab.choose(frames[1].id, extending: false, toggling: false)
            workspace.requestMetadataEmbedding(in: .jpeg)
            #expect(workspace.metadataEmbeddingRequest == nil)
            #expect(Set(try await workspace.metadataSaves.journal.records(in: tab.lease.url).map(\.id)) == Set(records.map(\.id)))
        }
    }

    @Test func recoveryPreservesTheOriginalWriteErrorWithoutResending() async throws {
        let gate = EmbeddingGate(pauses: 0, failingCall: 1)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            tab.choose(capture.id, extending: false, toggling: false)
            try await #require(workspace.rate(3, surfaceMode: .grid)).value
            let record = try #require(try await workspace.metadataSaves.journal.records(in: tab.lease.url).first)
            let reason = CocoaError(.fileWriteOutOfSpace).localizedDescription
            #expect(record.lastFailure?.contains(reason) == true)
            let inspector = try #require(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save)
            #expect(inspector.metadataError == nil && inspector.sidecarWriteProblem == nil)
            let warning = try #require(inspector.warning)
            #expect(warning.contains(capture.filename) && warning.contains("XMP sidecar saved."))
            #expect(warning.contains(reason))
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
            let xmp = try Data(contentsOf: capture.sidecar)
            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(gate.calls == 1)
            #expect(workspace.metadataSaves.pendingEmbeddings[record.id]?.canRetry == false)
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.message.contains(reason) == true)
            #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning == warning)
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)

            #expect(try Data(contentsOf: capture.sidecar) == xmp)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).map(\.id) == [record.id])
        }
    }

    @Test func quitDoesNotResumeAnInterruptedWrite() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let capture = frames[0]
            let plan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
            )
            _ = try await workspace.commitCaptureMetadata(plan, for: capture, in: tab, lease: tab.lease)
            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(gate.calls == 0)
            #expect(workspace.metadataPending.isEmpty)
            let quit = workspace.prepareToQuit(confirmStop: { true })
            #expect(await quit.value)
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).count == 1)
        }
    }

    @Test func laterSidecarEditKeepsAnUncertainOriginalUntouched() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            let plan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
            )
            let (_, pending) = try await workspace.commitCaptureMetadata(plan, for: capture, in: tab, lease: tab.lease)
            var uncertain = try #require(pending)
            uncertain.uncertain.insert(capture.primary.url)
            try workspace.metadataSaves.journal.save(uncertain)
            workspace.recoverMetadataEmbeddings(in: tab)
            try await waitUntil {
                workspace.metadataPending.isEmpty
                    && workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == true
            }

            tab.choose(capture.id, extending: false, toggling: false)
            workspace.rate(5, surfaceMode: .grid)
            await workspace.metadataSaves.writes[capture.id]?.value
            #expect(try await workspace.metadata.read(capture.sidecar).metadata.rating == 5)
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == true)
            let warning = try #require(InspectorPresentationSnapshot(workspace: workspace, tab: tab).save?.warning)
            #expect(warning.contains("unverified"))
            #expect(workspace.focusedMetadataActivity(in: .contactSheet) == warning)
            #expect(workspace.metadataSaves.pendingEmbeddings[uncertain.id]?.canRetry == false)
            let receipts = try await workspace.metadataSaves.journal.records(in: tab.lease.url)
            #expect(receipts.contains { $0.id == uncertain.id })
            #expect(receipts.allSatisfy { $0.uncertain.contains(capture.primary.url) })
        }
    }

    @Test func recoveryKeepsTheLatestReceiptWithoutResuming() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            let firstPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
            )
            let (_, firstPending) = try await workspace.commitCaptureMetadata(firstPlan, for: capture, in: tab, lease: tab.lease)
            let first = try #require(firstPending)
            let current = try #require(tab.byID[capture.id])
            let latestPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(5)), to: current, policy: .sidecarAndJPEG
            )
            let (_, latestPending) = try await workspace.commitCaptureMetadata(latestPlan, for: current, in: tab, lease: tab.lease)
            let latest = try #require(latestPending)

            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(workspace.metadataSaves.pendingEmbeddings[latest.id]?.canRetry == false)
            #expect(gate.calls == 0)
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)
            #expect(try await workspace.metadata.read(capture.sidecar).metadata.rating == 5)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).contains { $0.id == first.id })
        }
    }

    @Test(arguments: [true, false])
    func recoveryKeepsOlderReceiptsWhenPublicationIsUncertainOrTheOriginalChanged(uncertain: Bool) async throws {
        try await withFrames(count: 1, writer: XMPStore()) { workspace, tab, frames in
            let capture = frames[0]
            let firstPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
            )
            let (_, firstPending) = try await workspace.commitCaptureMetadata(firstPlan, for: capture, in: tab, lease: tab.lease)
            var first = try #require(firstPending)
            if uncertain {
                first.uncertain.insert(capture.primary.url)
                try workspace.metadataSaves.journal.save(first)
            }
            let current = try #require(tab.byID[capture.id])
            let latestPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(5)), to: current, policy: .sidecarAndJPEG
            )
            _ = try await workspace.commitCaptureMetadata(latestPlan, for: current, in: tab, lease: tab.lease)
            if !uncertain {
                let bytes = try Data(contentsOf: capture.primary.url)
                try bytes.write(to: capture.primary.url, options: .atomic)
                for try await scan in PhotoLibrary.scan(tab.lease.url) where scan.isComplete {
                    tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
                }
            }

            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(workspace.metadataSaves.pendingEmbeddings[first.id]?.canRetry == false)
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == true)
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)
            let records = try await workspace.metadataSaves.journal.records(in: tab.lease.url)
            #expect(records.count == 2)
            #expect(records.allSatisfy { $0.supersededReceipts?.contains(first.id) != true })
        }
    }

    @Test func recoveryVerifiesAnAlreadyAppliedEditWithoutWritingTheImageAgain() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            tab.choose(frames[0].id, extending: false, toggling: false)
            try await #require(workspace.rate(3, surfaceMode: .grid)).value
            let capture = try #require(tab.byID[frames[0].id])
            let bytes = try Data(contentsOf: capture.primary.url)
            let plan = try await workspace.metadata.planCaptureWrite(XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG)
            let (_, pending) = try await workspace.commitCaptureMetadata(plan, for: capture, in: tab, lease: tab.lease)
            let record = try #require(pending)
            workspace.reportMetadataSaveIssue("Embedding stopped before verification.", at: capture.primary.url, jobID: record.id)
            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(workspace.metadataSaves.pendingEmbeddings[record.id] == nil)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).isEmpty)
            #expect(try Data(contentsOf: capture.primary.url) == bytes)
            #expect(gate.calls == 1)
            let log = await workspace.jobLog.snapshot(matching: .init())
            #expect(log.currentErrors(since: .distantPast).isEmpty)
        }
    }

    @Test func manualEmbeddingCannotRetireAnImageOnlyReceiptOrAssumeMissingProof() async throws {
        try await withFrames(count: 1, writer: XMPStore()) { workspace, tab, frames in
            let capture = frames[0]
            let journal = workspace.metadataSaves.journal
            let plan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(4)), to: capture, policy: .jpeg
            )
            guard case .embedImages(let projections) = plan.mode else {
                Issue.record("Expected an image-only write.")
                return
            }
            let record = PendingMetadataEmbedding(
                id: UUID(), folder: tab.lease.url, captureID: capture.id, previousSidecarVersion: plan.expectedVersion,
                expectedImages: [capture.primary], remaining: projections, imageOnly: true
            )
            let missing = try await journal.retireVerifiedProjections(
                for: capture, from: capture.primary, to: capture.primary, in: tab.lease.url,
                at: plan.expectedVersion, requiresReceipt: true
            )
            #expect(!missing.canResolve && missing.retired.isEmpty)
            try await journal.checkpoint(record)
            let retained = try await journal.retireVerifiedProjections(
                for: capture, from: capture.primary, to: capture.primary, in: tab.lease.url,
                at: plan.expectedVersion, requiresReceipt: false
            )
            #expect(!retained.canResolve && retained.retired.isEmpty)
            let saved = try await journal.record(record.id, in: tab.lease.url)
            #expect(saved?.remaining == projections)
        }
    }

    @Test func explicitEmbeddingOfCurrentSavedMetadataResolvesOlderIndependentEditsAndTheirLogErrors() async throws {
        try await withFrames(count: 1, writer: XMPStore()) { workspace, tab, frames in
            let capture = frames[0]
            let captionPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(caption: .set("Pending caption")), to: capture, policy: .sidecarAndJPEG
            )
            let (_, captionPending) = try await workspace.commitCaptureMetadata(captionPlan, for: capture, in: tab, lease: tab.lease)
            let caption = try #require(captionPending)
            let current = try #require(tab.byID[capture.id])
            let ratingPlan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(5)), to: current, policy: .sidecarAndJPEG
            )
            _ = try await workspace.commitCaptureMetadata(ratingPlan, for: current, in: tab, lease: tab.lease)

            workspace.recoverMetadataEmbeddings(in: tab)
            await workspace.metadataSaves.recoveryTasks[tab.id]?.value
            #expect(workspace.metadataSaves.pendingEmbeddings[caption.id]?.canRetry == false)
            #expect(try await workspace.metadata.read(capture.sidecar).metadata.caption == "Pending caption")
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).caption == nil)
            let records = try await workspace.metadataSaves.journal.records(in: tab.lease.url)
            #expect(records.count == 2)
            #expect(records.allSatisfy { $0.supersededReceipts?.contains(caption.id) != true })
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == false)

            tab.choose(capture.id, extending: false, toggling: false)
            workspace.requestMetadataEmbedding(in: .jpeg)
            let request = try #require(workspace.metadataEmbeddingRequest)
            try await #require(workspace.embedMetadata(request)).value
            let embedded = try await workspace.metadata.readEmbedded(capture.primary.url)
            #expect(embedded.caption == "Pending caption")
            #expect(embedded.rating == 5)
            #expect(try await workspace.metadataSaves.journal.records(in: tab.lease.url).isEmpty)
            #expect(workspace.metadataSaves.pendingEmbeddings.isEmpty)
            let log = await workspace.jobLog.snapshot(matching: .init())
            let captionEvents = log.entries.filter { $0.jobID == caption.id }
            #expect(captionEvents.first?.step == "Done")
            #expect(captionEvents.contains { $0.severity == .error })
            #expect(log.currentErrors(since: .distantPast).isEmpty)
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
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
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
            try await workspace.awaitMetadataForDelivery([first])
            #expect(!workspace.jobStatuses(includingBriefMetadataJobs: true).contains { $0.workflow == .saveMetadata })
            let reader = XMPStore()
            #expect(try await reader.read(first.sidecar).metadata.iptc[.photoMechanicTag] == .text("True"))
            #expect(try await reader.readEmbedded(first.primary.url).iptc[.photoMechanicTag] == .text("True"))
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
            #expect(InspectorPresentationSnapshot(workspace: workspace, tab: tab).canQueueMarks)
            for command: ShortcutCommand in [.toggleTag, .rate4, .colorRed, .rate2, .toggleTag, .toggleTag] {
                let action = workspace.reviewCommandAction(command, surfaceMode: .grid)
                try #require(action.isEnabled)
                action.perform()
            }
            #expect(workspace.marksStore.entry(for: first.id).displayedRating == 2)
            #expect(workspace.marksStore.entry(for: first.id).displayedLabel == "Red")
            workspace.moveFocus(by: 1, surfaceMode: .grid)
            workspace.rate(3, surfaceMode: .grid)
            try await waitUntil { FileManager.default.fileExists(atPath: frames[1].sidecar.path) }
            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            let reader = XMPStore()
            for saved in [try await reader.read(first.sidecar).metadata, try await reader.readEmbedded(first.primary.url)] {
                #expect(saved.caption == "Keep this caption")
                #expect(saved.rating == 2)
                #expect(saved.label == "Red")
                #expect(saved.iptc[.photoMechanicTag] == .text("True"))
            }
            #expect(try await reader.read(frames[1].sidecar).metadata.rating == 3)
            #expect(workspace.marksStore.entry(for: first.id).error == nil)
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
                let image = try await reader.readEmbedded(photo.primary.url)
                #expect(sidecar.rating == expected[index].0 && sidecar.label == expected[index].1)
                #expect(image.rating == expected[index - 1].0 && image.label == expected[index - 1].1)
                #expect(workspace.requestedRating(for: photo.id) == 3)
                #expect(workspace.marksStore.entry(for: photo.id).displayedLabel == "Blue")
                gate.resume()
            }
            await workspace.metadataSaves.drainWrites()
            let final = try await reader.readEmbedded(photo.primary.url)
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
                let image = try await reader.readEmbedded(photo.primary.url)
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

    private func withFrames(
        count: Int, writer: XMPStore,
        _ test: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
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
            try (data as Data).write(to: photos.appending(path: String(format: "%02d.jpg", index)))
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), embeddingMetadataWriter: writer)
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
        try #require(frames.count == count)
        try await test(workspace, tab, frames)
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await predicate()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await predicate())
    }
}

private final class EmbeddingGate: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let release = DispatchSemaphore(value: 0)
    let pauses: Int
    let failingCall: Int?

    init(pauses: Int, failingCall: Int? = nil) {
        self.pauses = pauses
        self.failingCall = failingCall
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
        if call == failingCall { throw CocoaError(.fileWriteOutOfSpace) }
    }

    func resume() { release.signal() }
    func resumeAll() {
        for _ in 0..<pauses { resume() }
    }
}
