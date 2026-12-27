import Foundation
import Observation
import FrameReviewCore

@MainActor @Observable
final class MetadataDraftField {
    fileprivate(set) var value: IPTCValue?
    fileprivate(set) var invalidInput: String?
}

@MainActor @Observable
final class MetadataEditSession {
    fileprivate(set) var captureID: String
    @ObservationIgnored fileprivate(set) var draft: MetadataDraft?
    private(set) var capture: PhotoCapture?
    private(set) var baseline: XMPMetadata?
    private(set) var isDirty = false
    private(set) var invalidKeywordInput: String?
    fileprivate(set) var hasScheduledAutosave = false
    @ObservationIgnored var revision: MetadataDraftRevision?
    @ObservationIgnored private(set) var fields: [InspectorField: MetadataDraftField] = [:]

    // Only typing creates a new edit. A mark, a read or a completed save can
    // change the displayed draft without requesting another write.
    @ObservationIgnored private(set) var unsent: InspectorEdits = [:]
    @ObservationIgnored private var submitted: [InspectorField: (id: UUID, edit: SelectionMetadataFieldEdit)] = [:]

    init(captureID: String) { self.captureID = captureID }

    /// The exact capture remains readable even when its companions preclude writes.
    func readableDraft(for current: PhotoCapture) -> MetadataDraft? {
        guard let capture, let draft, capture == current || draft.matches(current) else { return nil }
        return draft
    }

    func recordEdits(_ updated: MetadataDraft) {
        guard let draft else { return }
        for (field, edit) in InspectorEdits(from: draft.value, to: updated.value) {
            let previous = submitted[field]?.edit ?? field.edit(in: draft.baseline)
            unsent[field] = edit == previous ? nil : edit
        }
    }

    func submit(_ edits: InspectorEdits, id: UUID) {
        for (field, edit) in edits {
            submitted[field] = (id, edit)
            if unsent[field] == edit { unsent[field] = nil }
        }
    }

    /// Returning to the old baseline normally cancels a pending edit. Once a
    /// copy has reserved that edit, the return is a separate change to the source.
    func retainRevertsAfterCopy(_ reserved: InspectorEdits, baseline: XMPMetadata) -> Bool {
        guard let draft else { return false }
        var retained = false
        for (field, edit) in reserved where !owns(field) {
            let current = field.edit(in: draft.value)
            guard current != edit, current == field.edit(in: baseline) else { continue }
            unsent[field] = current
            retained = true
        }
        return retained
    }

    func finish(_ id: UUID) {
        submitted = submitted.filter { $0.value.id != id }
    }

    private var hasSubmission: Bool { !submitted.isEmpty }

    func owns(_ field: InspectorField) -> Bool {
        unsent[field] != nil || submitted[field] != nil
    }

    // Explicit Save can also correct a failed write.
    var editsToSave: InspectorEdits {
        if !unsent.isEmpty || hasSubmission { return unsent }
        return draft?.edits ?? [:]
    }

    func field(for id: InspectorField) -> MetadataDraftField {
        if let field = fields[id] { return field }
        let field = MetadataDraftField()
        fields[id] = field
        refresh(field, id: id)
        return field
    }

    fileprivate func replaceDraft(_ value: MetadataDraft?) {
        if value == nil || (!hasSubmission && value?.isDirty == false) { unsent.removeAll() }
        draft = value
        if capture != value?.capture { capture = value?.capture }
        if baseline != value?.baseline { baseline = value?.baseline }
        isDirty = value?.isDirty == true
        if invalidKeywordInput != value?.invalidKeywordInput { invalidKeywordInput = value?.invalidKeywordInput }
        for (id, field) in fields { refresh(field, id: id) }
    }

    private func refresh(_ field: MetadataDraftField, id: InspectorField) {
        let value = draft.flatMap { id.draftValue(in: $0.value) }
        if field.value != value { field.value = value }
        let invalid = id == .metadata(.keywords) ? draft?.invalidKeywordInput : nil
        if field.invalidInput != invalid { field.invalidInput = invalid }
    }
}

/// Sessions outlive inspector views, so closing a pane never discards edits or scheduled saves.
@MainActor @Observable
final class MetadataDraftStore {
    @ObservationIgnored private var sessions: [String: MetadataEditSession] = [:]
    @ObservationIgnored let clock: ReviewDebounceClock
    // Keep focus changes proportional to pending saves, even after viewing thousands of captures.
    @ObservationIgnored private(set) var autosaves: [String: MetadataAutosave] = [:] {
        didSet { autosaveRevision &+= 1 }
    }
    private var autosaveRevision: UInt64 = 0

    // The popup observes changes to this list. Navigation can check the timers
    // without subscribing the current photo to every other photo's saves.
    var pendingAutosaveIDs: Dictionary<String, MetadataAutosave>.Keys {
        _ = autosaveRevision
        return autosaves.keys
    }

    init(clock: ReviewDebounceClock = .continuous) { self.clock = clock }

    func existingSession(for id: String) -> MetadataEditSession? { sessions[id] }
    func draft(for id: String) -> MetadataDraft? { existingSession(for: id)?.draft }

    /// Detach every source before reusing any ID. A verified rename advances
    /// the reviewed files. A scan may only change the grouping of the same photo.
    func followPhotos(_ changes: [String: PhotoCapture], renamed: Set<String>) {
        let moving = changes.compactMap { id, photo -> (MetadataEditSession, MetadataAutosave?, PhotoCapture)? in
            let moved = renamed.contains(id)
            guard let session = sessions[id], moved || session.draft?.source == photo.primary else { return nil }
            sessions[id] = nil
            if var draft = session.draft {
                draft.capture = moved ? photo : draft.capture.followingGrouping(of: photo)
                session.replaceDraft(draft)
            }
            return (session, autosaves.removeValue(forKey: id), photo)
        }
        for (session, request, photo) in moving {
            session.captureID = photo.id
            sessions[photo.id] = session
            if let request {
                request.capture = photo
                request.history.targets = [photo.id]
                autosaves[photo.id] = request
            }
        }
    }

    func hasDraft(for id: String) -> Bool { draft(for: id) != nil }

    func hasDirtyDraft(where includes: (PhotoCapture) -> Bool) -> Bool {
        sessions.values.contains { $0.isDirty && $0.capture.map(includes) == true }
    }

    func hasScheduledAutosave(for id: String) -> Bool { sessions[id]?.hasScheduledAutosave == true }

    func session(for id: String) -> MetadataEditSession {
        if let session = existingSession(for: id) { return session }
        let session = MetadataEditSession(captureID: id)
        sessions[id] = session
        return session
    }

    func recordEdits(_ draft: MetadataDraft, for id: String) {
        session(for: id).recordEdits(draft)
        setDraft(draft, for: id)
    }

    func setDraft(_ draft: MetadataDraft?, for id: String) {
        let session = session(for: id)
        guard session.draft != draft else { return }
        session.replaceDraft(draft)
    }

    func setAutosave(_ request: MetadataAutosave, for id: String) {
        autosaves[id] = request
        session(for: id).hasScheduledAutosave = true
    }

    func removeAutosave(for id: String) -> MetadataAutosave? {
        guard let request = autosaves.removeValue(forKey: id) else { return nil }
        session(for: id).hasScheduledAutosave = false
        return request
    }

    @discardableResult func removeDraft(for id: String) -> MetadataDraft? {
        guard let previous = draft(for: id) else { return nil }
        setDraft(nil, for: id)
        return previous
    }

    var draftSnapshot: [String: MetadataDraft] { sessions.compactMapValues(\.draft) }
}
