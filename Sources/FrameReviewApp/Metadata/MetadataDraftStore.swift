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
    @ObservationIgnored private(set) var fields: [InspectorField: MetadataDraftField] = [:]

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
        isDirty = value?.isDirty == true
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
    @ObservationIgnored private let persistence: WorkspaceStore?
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
    @ObservationIgnored private var needsCheckpoint = false
    @ObservationIgnored private var checkpointTimer: Task<Void, Never>?
    @ObservationIgnored private var pendingCheckpoint: Task<Bool, Never>?
    @ObservationIgnored let recoveryReadError: String?
    @ObservationIgnored var recoveredIDs: Set<String> = []
    private(set) var checkpointError: String?

    init(clock: ReviewDebounceClock = .continuous, persistence: WorkspaceStore? = nil,
         initial: Result<[String: MetadataDraft], any Error>? = nil) {
        self.clock = clock
        self.persistence = persistence
        let restored: [String: MetadataDraft]
        do {
            restored = try initial?.get() ?? persistence?.loadMetadataDrafts() ?? [:]
            recoveryReadError = nil
        } catch {
            recoveryReadError = "Local caption drafts could not be opened. \(error.localizedDescription)"
            return
        }
        for (id, draft) in restored where draft.isDirty {
            session(for: id).replaceDraft(draft)
            recoveredIDs.insert(id)
        }
    }

    var hasUncheckpointedChanges: Bool { needsCheckpoint || pendingCheckpoint != nil }

    func draft(for id: String) -> MetadataDraft? { sessions[id]?.draft }

    func hasDraft(for id: String) -> Bool { draft(for: id) != nil }

    func hasScheduledAutosave(for id: String) -> Bool { sessions[id]?.hasScheduledAutosave == true }

    func session(for id: String) -> MetadataEditSession {
        if let session = sessions[id] { return session }
        let session = MetadataEditSession(captureID: id)
        sessions[id] = session
        return session
    }

    func setDraft(_ draft: MetadataDraft?, for id: String) {
        let session = session(for: id)
        guard session.draft != draft else { return }
        let wasDirty = session.isDirty
        session.replaceDraft(draft)
        if !session.isDirty { recoveredIDs.remove(id) }
        guard wasDirty || session.isDirty else { return }
        needsCheckpoint = true
        guard persistence != nil, checkpointTimer == nil, pendingCheckpoint == nil else { return }
        checkpointTimer = Task { [weak self, clock] in
            do { try await clock.sleep(.milliseconds(450)) } catch { return }
            guard !Task.isCancelled else { return }
            _ = self?.flushCheckpoint()
        }
    }

    func setVerifiedDraft(_ draft: MetadataDraft, for id: String) {
        recoveredIDs.remove(id)
        setDraft(draft, for: id)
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

    func flushCheckpoint() -> Task<Bool, Never>? {
        checkpointTimer?.cancel()
        checkpointTimer = nil
        if let pendingCheckpoint { return pendingCheckpoint }
        guard needsCheckpoint, let persistence else { return nil }
        pendingCheckpoint = Task { [weak self] in
            guard let self else { return false }
            defer { pendingCheckpoint = nil }
            while needsCheckpoint {
                let dirty = sessions.compactMapValues { $0.isDirty ? $0.draft : nil }
                if let recoveryReadError {
                    // Never replace an unreadable checkpoint, even after an explicit XMP save.
                    guard dirty.isEmpty else {
                        checkpointError = recoveryReadError
                        return false
                    }
                    needsCheckpoint = false
                    break
                }
                // Edits made while the actor writes set the flag again and join this flush.
                needsCheckpoint = false
                do {
                    try await persistence.saveMetadataDrafts(dirty)
                } catch {
                    needsCheckpoint = true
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
