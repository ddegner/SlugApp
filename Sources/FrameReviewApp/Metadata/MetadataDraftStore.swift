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
    let captureID: String
    @ObservationIgnored fileprivate(set) var draft: MetadataDraft?
    private(set) var source: PhotoFile?
    private(set) var baseline: XMPMetadata?
    private(set) var isDirty = false
    private(set) var invalidKeywordInput: String?
    fileprivate(set) var hasScheduledAutosave = false
    @ObservationIgnored var revision: MetadataDraftRevision?
    @ObservationIgnored var autosave: MetadataAutosave?
    @ObservationIgnored private var fields: [InspectorField: MetadataDraftField] = [:]

    init(captureID: String) { self.captureID = captureID }

    func field(for id: InspectorField) -> MetadataDraftField {
        if let field = fields[id] { return field }
        let field = MetadataDraftField()
        fields[id] = field
        refresh(field, id: id)
        return field
    }

    fileprivate func replaceDraft(_ value: MetadataDraft?) {
        draft = value
        if source != value?.source { source = value?.source }
        if baseline != value?.baseline { baseline = value?.baseline }
        if isDirty != (value?.isDirty == true) { isDirty = value?.isDirty == true }
        if invalidKeywordInput != value?.invalidKeywordInput { invalidKeywordInput = value?.invalidKeywordInput }
        for (id, field) in fields { refresh(field, id: id) }
    }

    private func refresh(_ field: MetadataDraftField, id: InspectorField) {
        let value: IPTCValue? = switch id {
        case .metadata(.keywords): draft.map { .list($0.value.keywords) }
        case .metadata(let id): id.textPath.flatMap { draft?.value[keyPath: $0] }.map(IPTCValue.text)
        case .iptc(let id): draft?.value.iptc[id]
        case .capture: nil
        }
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
    @ObservationIgnored private var persistence: WorkspaceStore?
    @ObservationIgnored private var draftRevision: UInt64 = 0
    @ObservationIgnored private var checkpointRevision: UInt64 = 0
    @ObservationIgnored private var checkpointTimer: Task<Void, Never>?
    @ObservationIgnored private(set) var pendingCheckpoint: Task<Bool, Never>?
    @ObservationIgnored private var recoveryReadError: String?
    @ObservationIgnored var recoveredIDs: Set<String> = []
    private(set) var checkpointError: String?

    init(clock: ReviewDebounceClock = .continuous) { self.clock = clock }

    func configurePersistence(_ store: WorkspaceStore, readError: String? = nil) {
        persistence = store
        recoveryReadError = readError
    }

    var hasUncheckpointedChanges: Bool { draftRevision != checkpointRevision }

    func session(for id: String) -> MetadataEditSession {
        if let session = sessions[id] { return session }
        let session = MetadataEditSession(captureID: id)
        sessions[id] = session
        return session
    }

    func setDraft(_ draft: MetadataDraft?, for id: String) {
        let session = session(for: id)
        guard session.draft != draft else { return }
        let oldDirty = session.draft.flatMap { $0.isDirty ? $0 : nil }
        let dirty = draft.flatMap { $0.isDirty ? $0 : nil }
        session.replaceDraft(draft)
        if dirty == nil { recoveredIDs.remove(id) }
        guard oldDirty != dirty else { return }
        draftRevision &+= 1
        guard persistence != nil, checkpointTimer == nil, pendingCheckpoint == nil else { return }
        checkpointTimer = Task { [weak self, clock] in
            do { try await clock.sleep(.milliseconds(450)) } catch { return }
            _ = self?.flushCheckpoint()
        }
    }

    func setAutosave(_ request: MetadataAutosave?, for id: String) {
        let session = session(for: id)
        session.autosave = request
        if session.hasScheduledAutosave != (request != nil) { session.hasScheduledAutosave = request != nil }
    }

    @discardableResult func removeAutosave(for id: String) -> MetadataAutosave? {
        let previous = session(for: id).autosave
        setAutosave(nil, for: id)
        return previous
    }

    @discardableResult func removeDraft(for id: String) -> MetadataDraft? {
        let previous = session(for: id).draft
        setDraft(nil, for: id)
        return previous
    }

    var draftSnapshot: [String: MetadataDraft] { sessions.compactMapValues(\.draft) }
    var autosaves: [String: MetadataAutosave] { sessions.compactMapValues(\.autosave) }

    func restore(_ drafts: [String: MetadataDraft]) {
        for (id, draft) in drafts { session(for: id).replaceDraft(draft) }
        recoveredIDs = Set(drafts.filter { $0.value.isDirty }.keys)
    }

    func flushCheckpoint() -> Task<Bool, Never>? {
        checkpointTimer?.cancel()
        checkpointTimer = nil
        if let pendingCheckpoint { return pendingCheckpoint }
        guard hasUncheckpointedChanges, let persistence else { return nil }
        pendingCheckpoint = Task { [weak self] in
            guard let self else { return false }
            defer { pendingCheckpoint = nil }
            if let recoveryReadError {
                if !draftSnapshot.values.contains(where: \.isDirty) {
                    checkpointRevision = draftRevision
                    return true
                }
                checkpointError = recoveryReadError
                return false
            }
            while hasUncheckpointedChanges {
                let revision = draftRevision
                let dirty = draftSnapshot.filter { $0.value.isDirty }
                do {
                    try await persistence.saveMetadataDrafts(dirty)
                    checkpointRevision = revision
                } catch {
                    checkpointError = "Couldn’t save local caption drafts. \(error.localizedDescription)"
                    return false
                }
            }
            checkpointError = nil
            return true
        }
        return pendingCheckpoint
    }

    isolated deinit { checkpointTimer?.cancel() }
}
