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
            let initialWrite = try #require(workspace.focusedMetadataWrites[frame.id])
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

    @Test func batchesPrepareSixteenSidecarsAndAnInteractiveWriteGoesFirst() async throws {
        let gate = EmbeddingGate(pauses: 3)
        try await withFrames(count: 18, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            let interactive = frames[17]
            tab.selection = Set(frames.prefix(17).map(\.id))
            tab.focus = frames[15].id
            let batch = try await workspace.startBatchTemplate(CaptionTemplate(caption: "Batch caption"))
            try await waitUntil { gate.calls == 1 }
            try await waitUntil { FileManager.default.fileExists(atPath: frames[15].sidecar.path) }
            #expect(!FileManager.default.fileExists(atPath: frames[16].sidecar.path))
            #expect(workspace.handoffBlock(for: frames[15]) != nil)
            #expect(batch.verified == 0)
            let saved = try await workspace.metadata.read(frames[15].sidecar)
            #expect(saved.metadata.caption == "Batch caption")
            try await waitUntil {
                let current = tab.byID[frames[15].id]
                return current.flatMap { workspace.inspectorDraft(for: $0) }?.value.caption == "Batch caption"
            }

            tab.choose(interactive.id, extending: false, toggling: false)
            workspace.rate(4, surfaceMode: .grid)
            try await waitUntil { workspace.queuedMarkEmbeddings[interactive.id] != nil }
            #expect(gate.calls == 1)
            #expect(try await workspace.metadata.read(interactive.sidecar).metadata.rating == 4)

            gate.resume()
            try await waitUntil { gate.calls == 2 }
            gate.resume()
            try await waitUntil { gate.calls == 3 }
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

    @Test func queuedRatingCorrectionSavesItsSidecarBeforeTheImageWorkerIsFree() async throws {
        let gate = EmbeddingGate(pauses: 1)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            defer { gate.resumeAll() }
            tab.choose(frames[0].id, extending: false, toggling: false)
            workspace.rate(1, surfaceMode: .grid)
            try await waitUntil { gate.calls == 1 }
            let second = frames[1]
            tab.choose(second.id, extending: false, toggling: false)
            workspace.rate(2, surfaceMode: .grid)
            try await waitUntil { workspace.queuedMarkEmbeddings[second.id] != nil }
            #expect(try await workspace.metadata.read(second.sidecar).metadata.rating == 2)
            workspace.rate(5, surfaceMode: .grid)
            try await waitUntil { (try? await workspace.metadata.read(second.sidecar).metadata.rating) == 5 }
            #expect(gate.calls == 1)
            #expect(try await workspace.metadata.readEmbedded(second.primary.url).rating == nil)
            let records = try await workspace.metadataEmbeddingJournal.records(in: tab.lease.url)
            #expect(records.filter { $0.captureID == second.id }.count == 2)
            #expect(records.contains { $0.captureID == second.id && $0.supersededReceipts?.count == 1 })

            gate.resume()
            let flush = try #require(workspace.flushPendingSaves())
            #expect(await flush.value)
            #expect(gate.calls == 2)
            #expect(try await workspace.metadata.readEmbedded(second.primary.url).rating == 5)
            #expect(try await workspace.metadataEmbeddingJournal.records(in: tab.lease.url).isEmpty)
        }
    }

    @Test func recoverySkipsDisabledProjectionButKeepsUncertainPublication() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 2, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            for (index, capture) in frames.enumerated() {
                let plan = try await workspace.metadata.planCaptureWrite(
                    XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
                )
                let (_, pending) = try await workspace.commitCaptureMetadata(plan, for: capture, lease: tab.lease)
                if index == 1 {
                    var uncertain = try #require(pending)
                    uncertain.uncertain.insert(capture.primary.url)
                    try workspace.metadataEmbeddingJournal.save(uncertain)
                }
            }
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.recoverMetadataEmbeddings(in: tab)
            try await waitUntil {
                workspace.metadataPending.isEmpty
                    && workspace.metadataEmbeddingIssue(for: frames[1], format: .jpeg)?.publicationUncertain == true
            }
            let records = try await workspace.metadataEmbeddingJournal.records(in: tab.lease.url)
            #expect(records.map(\.captureID) == [frames[1].id])
            #expect(workspace.metadataEmbeddingIssue(for: frames[0], format: .jpeg) == nil)
            #expect(gate.calls == 0)
            for capture in frames {
                #expect(try await workspace.metadata.read(capture.sidecar).metadata.rating == 3)
                #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == nil)
            }
            tab.choose(frames[1].id, extending: false, toggling: false)
            workspace.requestMetadataEmbedding(in: .jpeg)
            let request = try #require(workspace.metadataEmbeddingRequest)
            try await #require(workspace.embedMetadata(request)).value
            #expect(workspace.metadataEmbeddingIssue(for: frames[1], format: .jpeg) == nil)
            #expect(try await workspace.metadataEmbeddingJournal.records(in: tab.lease.url).isEmpty)
            #expect(try await workspace.metadata.readEmbedded(frames[1].primary.url).rating == 3)
        }
    }

    @Test func newerAutomaticWriteDoesNotClearAnUncertainReceipt() async throws {
        let gate = EmbeddingGate(pauses: 0)
        try await withFrames(count: 1, writer: XMPStore(beforePublish: gate.pause)) { workspace, tab, frames in
            let capture = frames[0]
            let plan = try await workspace.metadata.planCaptureWrite(
                XMPPatch(rating: .set(3)), to: capture, policy: .sidecarAndJPEG
            )
            let (_, pending) = try await workspace.commitCaptureMetadata(plan, for: capture, lease: tab.lease)
            var uncertain = try #require(pending)
            uncertain.uncertain.insert(capture.primary.url)
            try workspace.metadataEmbeddingJournal.save(uncertain)
            workspace.recoverMetadataEmbeddings(in: tab)
            try await waitUntil {
                workspace.metadataPending.isEmpty
                    && workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == true
            }

            tab.choose(capture.id, extending: false, toggling: false)
            workspace.rate(5, surfaceMode: .grid)
            await workspace.focusedMetadataWrites[capture.id]?.value
            #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == 5)
            #expect(workspace.metadataEmbeddingIssue(for: capture, format: .jpeg)?.publicationUncertain == true)
            #expect(try await workspace.metadataEmbeddingJournal.records(in: tab.lease.url).map(\.id) == [uncertain.id])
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

        let workspace = Workspace(supportDirectory: root.appending(path: "Support"), embeddingMetadataWriter: writer)
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        workspace.transferReservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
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

    init(pauses: Int) { self.pauses = pauses }
    var calls: Int { count.withLock { $0 } }

    func pause() throws {
        let call = count.withLock {
            $0 += 1
            return $0
        }
        guard call <= pauses else { return }
        guard release.wait(timeout: .now() + .seconds(10)) == .success else {
            throw CocoaError(.userCancelled)
        }
    }

    func resume() { release.signal() }
    func resumeAll() {
        for _ in 0..<pauses { resume() }
    }
}
