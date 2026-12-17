import FrameReviewCore
import Foundation
import Observation

struct InspectorPresentationSnapshot: Equatable {
    let capture: PhotoCapture?
    let mark: LocalMark
    let label: String
    let rating: Int
    let pending: Bool
    let reviewMarkWritePending: Bool
    private let ratingWritePending: Bool
    let draft: MetadataDraft?
    let availableDraft: MetadataDraft?
    let isLoadingDraft: Bool
    let metadataError: String?
    let sidecarWriteProblem: String?
    let checkpointError: String?
    let transferBlock: String?
    #if FRAME_REVIEW_PROFILE_PREVIEW
    let profileIndex: Int
    #endif

    @MainActor init(workspace: Workspace, tab: ReviewTab, mode: ReviewMode? = nil) {
        capture = tab.focused(in: mode ?? workspace.activeReviewMode)
        let id = capture?.id
        #if FRAME_REVIEW_PROFILE_PREVIEW
        profileIndex = id.flatMap { tab.position[$0] } ?? -1
        #endif
        mark = id.flatMap { workspace.marksStore.entry(for: $0).localMark } ?? LocalMark()
        label = id.flatMap { workspace.marksStore.entry(for: $0).portableLabel } ?? (mark.label == .none ? "" : mark.label.title)
        let activeMarkWrite = id.flatMap { workspace.metadataSaves.pendingMarks[$0] }
        reviewMarkWritePending = activeMarkWrite != nil
        ratingWritePending = activeMarkWrite?.current.value.rating != nil
        rating = id.flatMap { workspace.requestedRating(for: $0) ?? workspace.marksStore.entry(for: $0).rating } ?? 0
        pending = id.map { workspace.marksStore.entry(for: $0).isPending } ?? false
        draft = id.flatMap { workspace.draftStore.session(for: $0).draft }
        let verifiedDraft = capture.flatMap { workspace.inspectorDraft(for: $0) }
        availableDraft = verifiedDraft
        isLoadingDraft = id.map { workspace.focusedMetadataRequest?.captureID == $0 && verifiedDraft == nil } ?? false
        metadataError = id.flatMap { workspace.marksStore.entry(for: $0).error }
        sidecarWriteProblem = capture.flatMap { workspace.sidecarWriteProblem(for: $0) }
        checkpointError = draft?.isDirty == true ? workspace.draftCheckpointError : nil
        transferBlock = capture.flatMap { workspace.transferBlock(for: $0) }
    }

    func hasEditableDraft(autosaving: Bool) -> Bool {
        // Rating writes touch a separate field, and draft autosave waits for them to finish.
        availableDraft != nil && (!pending || ratingWritePending || autosaving)
    }
}

@MainActor @Observable
final class ContactSheetInspectorPresentation {
    private(set) var snapshot: InspectorPresentationSnapshot?

    @ObservationIgnored private let wait: @MainActor () async throws -> Void
    @ObservationIgnored private var tabID: UUID?
    @ObservationIgnored private var observationID = UUID()
    @ObservationIgnored private var observation: ObservationTracking.Token?
    @ObservationIgnored private var next: InspectorPresentationSnapshot?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    init(wait: @escaping @MainActor () async throws -> Void = {
        // Give the image window a presentation turn before rebuilding the other window's inspector.
        try await Task.sleep(for: .milliseconds(65))
    }) {
        self.wait = wait
    }

    func deferUpdates(for tab: UUID, read: @escaping @MainActor () -> InspectorPresentationSnapshot?) {
        guard tabID != tab else { return }
        resumeLiveUpdates()
        // Present the first frame before continuous observation starts on the next actor turn.
        guard let initial = read() else { return }
        tabID = tab
        snapshot = initial
        next = initial
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record("contact_inspector_deferred", index: initial.profileIndex)
        #endif
        observation = withContinuousObservation(options: .didSet) { [weak self, id = observationID] _ in
            // A queued callback can outlive its token, even when reopening the same tab.
            guard let self, observationID == id else { return }
            guard let current = read() else {
                resumeLiveUpdates()
                return
            }
            schedule(current, read: read)
        }
    }

    func resumeLiveUpdates() {
        guard tabID != nil else { return }
        pending?.cancel()
        pending = nil
        observationID = UUID()
        observation = nil
        tabID = nil
        next = nil
        snapshot = nil
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record("contact_inspector_live")
        #endif
    }

    func snapshot(for tab: UUID) -> InspectorPresentationSnapshot? {
        let presented = snapshot
        return tabID == tab ? presented : nil
    }

    func permitsEditing(_ capture: PhotoCapture, current: PhotoCapture?, in tab: UUID) -> Bool {
        snapshot(for: tab) == nil && current == capture
    }

    private func schedule(
        _ current: InspectorPresentationSnapshot, read: @escaping @MainActor () -> InspectorPresentationSnapshot?
    ) {
        guard current != next else { return }
        next = current
        pending?.cancel()
        pending = Task(priority: .utility) { [weak self, wait] in
            // Compare outside observation so publishing a snapshot cannot trigger another read.
            guard !Task.isCancelled, let displayed = self?.snapshot else { return }
            guard displayed != current else {
                self?.pending = nil
                return
            }
            do { try await wait() } catch { return }
            guard let self, !Task.isCancelled else { return }
            pending = nil
            guard let latest = read() else {
                resumeLiveUpdates()
                return
            }
            guard latest == current else {
                next = snapshot
                #if FRAME_REVIEW_PROFILE_PREVIEW
                ReviewLatencyProfile.record("contact_inspector_discarded", index: current.profileIndex)
                #endif
                return
            }
            snapshot = latest
            #if FRAME_REVIEW_PROFILE_PREVIEW
            ReviewLatencyProfile.record("contact_inspector_published", index: latest.profileIndex)
            #endif
        }
    }
}
