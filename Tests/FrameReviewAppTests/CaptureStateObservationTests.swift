import Foundation
import FrameReviewCore
import Observation
import os
import Testing
@testable import FrameReviewApp

@MainActor
struct CaptureStateObservationTests {
    @Test func theFirstWriteNotifiesAnEmptyPendingSummary() {
        let store = ReviewMarksStore()
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = store.pendingIDs } onChange: {
            notifications.withLock { $0 += 1 }
        }
        store.beginWrite("first")
        #expect(notifications.withLock { $0 } == 1)
        #expect(store.pendingIDs == ["first"])
    }

    @Test func recoveryAvailabilityObservesBusyTabsRatherThanTaskHandles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-RecoveryObservation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = workspace.metadataSaves.recovering } onChange: {
            notifications.withLock { $0 += 1 }
        }
        let tabID = UUID()
        let task = Task<Void, Never> {}
        workspace.metadataSaves.beginRecovery(task, in: tabID)
        #expect(notifications.withLock { $0 } == 1)
        #expect(workspace.metadataSaves.recovering == [tabID])
        workspace.metadataSaves.endRecovery(in: tabID)
        #expect(workspace.metadataSaves.recovering.isEmpty)
        #expect(workspace.metadataSaves.recoveryTasks.isEmpty)
    }

    @Test func idleGestureCancellationDoesNotInvalidateTheViewport() {
        let transform = PreviewTransform()
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = transform.interaction } onChange: {
            notifications.withLock { $0 += 1 }
        }
        transform.cancel()
        #expect(notifications.withLock { $0 } == 0)
        let geometry = PreviewGeometry(viewport: CGSize(width: 600, height: 400),
            pixels: CGSize(width: 1800, height: 1200), backingScale: 1, magnification: .pixels)
        transform.beginDrag(in: geometry)
        transform.cancel()
        #expect(notifications.withLock { $0 } == 1)
    }

    @Test func overlappingReadsKeepLoadingUntilEveryOwnerFinishes() {
        let store = ReviewMarksStore()
        let first = store.beginRead(["first"])
        let overlapping = store.beginRead(["first", "second"])
        store.endRead(["first"], token: first)
        #expect(store.entry(for: "first").isLoading)
        store.endRead(["first", "second"], token: overlapping)
        #expect(!store.entry(for: "first").isLoading && !store.entry(for: "second").isLoading)
        #expect(store.entry(for: "first").rating == nil)
    }

    @Test func aMarkMutationDoesNotNotifyAnotherCapture() {
        let store = ReviewMarksStore()
        let first = store.entry(for: "first")
        let second = store.entry(for: "second")
        #expect(store.entry(for: "first") === first)
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = second.rating; _ = second.localMark; _ = second.error } onChange: {
            notifications.withLock { $0 += 1 }
        }
        store.setRating(4, for: "first")
        store.setLocalMark(LocalMark(picked: true), for: "first")
        store.setError("retry", for: "first")
        #expect(notifications.withLock { $0 } == 0)
        #expect(second.rating == nil)
        store.setRating(0, for: "second")
        #expect(notifications.withLock { $0 } == 1)
        #expect(store.ratingSnapshot == ["first": 4, "second": 0])
    }

    @Test func editingCaptionDoesNotNotifyAnotherFieldOrPhoto() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-Observation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appending(path: "Photo.jpg"))
        var capture: PhotoCapture?
        for try await batch in PhotoLibrary.scan(root) where batch.isComplete { capture = batch.captures.first }
        let photo = try #require(capture)
        let snapshot = try await XMPStore().read(photo.sidecar)
        let store = MetadataDraftStore()
        var draft = MetadataDraft(source: photo.primary, snapshot: snapshot,
                                  baseline: snapshot.metadata, value: snapshot.metadata)
        store.setDraft(draft, for: photo.id)
        let session = store.session(for: photo.id)
        #expect(session === store.session(for: photo.id))
        let headline = session.field(for: .metadata(.headline))
        let other = store.session(for: "other").field(for: .metadata(.caption))
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = headline.value; _ = other.value } onChange: {
            notifications.withLock { $0 += 1 }
        }
        draft.value.caption = "A caption"
        store.setDraft(draft, for: photo.id)
        #expect(notifications.withLock { $0 } == 0)
        #expect(session.field(for: .metadata(.caption)).value == .text("A caption"))
        #expect(session.isDirty)
        #expect(store.draftSnapshot[photo.id] == draft)
    }
}
