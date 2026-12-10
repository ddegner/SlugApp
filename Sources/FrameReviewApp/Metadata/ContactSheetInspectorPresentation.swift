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

    @MainActor init(workspace: Workspace, tab: ReviewTab) {
        capture = tab.focused
        let id = capture?.id
        #if FRAME_REVIEW_PROFILE_PREVIEW
        profileIndex = id.flatMap { tab.position[$0] } ?? -1
        #endif
        mark = id.flatMap { workspace.marksStore.entry(for: $0).localMark } ?? LocalMark()
        label = id.flatMap { workspace.marksStore.entry(for: $0).portableLabel } ?? (mark.label == .none ? "" : mark.label.title)
        let activeMarkWrite = id.flatMap { workspace.requestedMarks[$0] }
        reviewMarkWritePending = activeMarkWrite != nil
        ratingWritePending = activeMarkWrite?.value.rating != nil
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
    @ObservationIgnored private var read: (() -> InspectorPresentationSnapshot?)?
    @ObservationIgnored private var next: InspectorPresentationSnapshot?
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    init(wait: @escaping @MainActor () async throws -> Void = {
        // Give the image window a presentation turn before rebuilding the other window's inspector.
        try await Task.sleep(for: .milliseconds(65))
    }) {
        self.wait = wait
    }

    func deferUpdates(for tab: UUID, read: @escaping () -> InspectorPresentationSnapshot?) {
        guard tabID != tab else { return }
        resumeLiveUpdates()
        guard let initial = read() else { return }
        tabID = tab
        self.read = read
        snapshot = initial
        next = snapshot
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record("contact_inspector_deferred", index: initial.profileIndex)
        #endif
        observe(observationID)
    }

    func resumeLiveUpdates() {
        guard tabID != nil else { return }
        pending?.cancel()
        pending = nil
        observationID = UUID()
        tabID = nil
        read = nil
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

    private func observe(_ id: UUID) {
        guard observationID == id, let read else { return }
        let latest = withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe(id) }
        }
        guard let current = latest else {
            resumeLiveUpdates()
            return
        }
        guard current != next else { return }
        next = current
        pending?.cancel()
        pending = nil
        guard current != snapshot else { return }
        pending = Task(priority: .utility) { [weak self, wait] in
            do { try await wait() } catch { return }
            guard let self, !Task.isCancelled, observationID == id else { return }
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
