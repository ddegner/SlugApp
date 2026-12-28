import Foundation
import FrameReviewCore
import Observation

/// One reusable draft follows the photographer, even if a pane is hidden, a tab
/// is closed or a new folder has no selection. Only Apply captures a target.
/// Submitted runs execute independently in `MetadataWorker` and never lock out
/// editing, loading a newer template, or applying to another selection.
@MainActor @Observable
final class BatchTemplateSession {
    enum Origin: Equatable {
        case current, named(UUID), detached(String)
    }

    var window: ReviewWindow?
    let tabNavigation = IngestTabNavigation()
    var editing = CaptionTemplateEditSession(saved: CaptionTemplate())
    var origin = Origin.current
    var initialized = false
    var slug = ""
    var sequence = "00001"
    var revision = UUID()
    var accepted: HiddenMetadataChanges?
    var applyingTo: BatchTemplateSelection?
    @ObservationIgnored private var activeRuns: [UUID: Task<Void, Never>] = [:]
    private var activeRunCount = 0
    @ObservationIgnored private var latestRunID: UUID?
    var execution: BatchTemplateExecution?
    var locationWarning: String?
    var status: String?
    var issues: BatchTemplateResult?

    var hasActiveRuns: Bool { activeRunCount > 0 }
    var busy: Bool { hasActiveRuns }
    /// Editing and loading stay enabled while the local or server worker applies an earlier template.
    var canEditTemplate: Bool { true }

    var preparation: Task<Void, Never>? {
        _ = activeRunCount
        return latestRunID.flatMap { activeRuns[$0] } ?? activeRuns.values.first
    }

    func waitForAllRuns() async {
        while let next = activeRuns.values.first {
            await next.value
        }
    }

    func load(_ saved: CaptionTemplate, origin: Origin, details: CaptionTemplate) {
        editing = CaptionTemplateEditSession(saved: saved, details: details)
        self.origin = origin
        initialized = true
        reset()
    }

    func reset() {
        revision = UUID()
        latestRunID = nil
        accepted = nil
        status = nil
        issues = nil
        locationWarning = nil
    }

    var sequenceStart: Int? {
        guard !sequence.isEmpty, sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(sequence)
    }

    func inherited(from details: CaptionTemplate) -> Set<MetadataTemplateField> {
        guard editing.saved.hasStoredValues else { return [] }
        return Set(details.appliedFields.filter { !editing.saved.suppliesField($0) })
    }

    func hidden(_ fields: BatchTemplateFields, for selection: BatchTemplateSelection?) -> HiddenMetadataChanges {
        .init(layout: fields.layout, patch: fields.preparation.patch,
              gps: fields.lookupAllowed ? fields.preparation.requestedGPSFields : [], selection: selection?.scope)
    }

    func applyAction(_ fields: BatchTemplateFields, to selection: BatchTemplateSelection?,
                     in workspace: Workspace, enabled: Bool = true) -> ReviewCommandAction {
        // A per-photo read failure is already in Issues and Log. Keep Apply
        // unavailable without turning that failure into a template error.
        if let selection, let server = workspace.serverReview, selection.scope.tabID == server.tab.id,
           selection.scope.captureIDs.contains(where: { server.fields[$0]?.problem != nil }) {
            return .unavailable
        }
        let sequenceIssue = fields.preparation.requiredVariables.contains("sequence") && sequenceStart == nil
            ? "Enter a valid starting sequence." : nil
        let issue = fields.templateToApply.validationError?.localizedDescription
            ?? fields.preparation.inputIssue(slug: slug) ?? workspace.batchTemplateConflict(for: selection) ?? sequenceIssue
        let ready = enabled && issue == nil && (selection?.scope.count ?? 0) > 0 && !workspace.hasReviewModal
            && !fields.checked.isEmpty && fields.preparation.hasWork && !hidden(fields, for: selection).requiresReview(accepted)
        return ReviewCommandAction(isEnabled: ready, reason: issue) {
            self.apply(fields, to: selection, in: workspace)
        }
    }

    func apply(_ fields: BatchTemplateFields, to selection: BatchTemplateSelection?, in workspace: Workspace) {
        guard let selection, workspace.metadataLayout(for: .batch) == fields.layout, editing.draft == fields.templateToApply,
              workspace.preferences.automaticLocationLookupEnabled == fields.lookupAllowed,
              applyAction(fields, to: selection, in: workspace).isEnabled else { return }
        status = nil
        locationWarning = nil
        issues = nil
        applyingTo = selection
        let submittedOrigin = origin
        let submittedSaved = editing.saved
        let submittedDraft = editing.draft
        let submittedRevision = revision
        do {
            let job = try workspace.startBatchTemplate(fields.templateToApply, slug: slug, sequenceStart: sequenceStart ?? 1,
                                                        matching: selection)
            let runID = job.jobID
            latestRunID = runID
            execution = job
            let task = Task {
                defer {
                    activeRuns.removeValue(forKey: runID)
                    activeRunCount = activeRuns.count
                    if execution?.jobID == runID {
                        execution = nil
                        applyingTo = nil
                    }
                }
                await job.waitForCompletion()
                // Never let a late run reset a newer loaded template, clear newer edits,
                // or overwrite a newer run's status and issues.
                let editorMatchesSubmission = latestRunID == runID
                    && revision == submittedRevision
                    && origin == submittedOrigin
                    && editing.saved == submittedSaved
                    && editing.draft == submittedDraft
                guard editorMatchesSubmission else { return }
                if let error = job.preparationError { status = error; return }
                guard let result = job.result else { return }
                if result.isSuccessful {
                    let details = workspace.ingestCreatorDefaults
                    if editing.saved.hasStoredValues {
                        let rows = editing.saved.jobCreatorFields(from: details).filter { !editing.saved.suppliesField($0) }
                        editing.resetCreatorDetails(Array(rows), defaults: details)
                    }
                    revision = UUID()
                } else {
                    issues = result
                }
                if selection.matches(workspace.activeTab) {
                    locationWarning = result.locationWarning
                }
            }
            activeRuns[runID] = task
            activeRunCount = activeRuns.count
        } catch {
            applyingTo = nil
            status = error.localizedDescription
        }
    }
}

/// Keep the displayed defaults and the saved baseline together. Reconstructing
/// the draft from its preset would lose unchecked values and the Revert target.
@MainActor
final class BatchTemplateLoad {
    struct State {
        let editing: CaptionTemplateEditSession
        let origin: BatchTemplateSession.Origin

        @MainActor init(_ editor: BatchTemplateSession) {
            editing = editor.editing
            origin = editor.origin
        }
    }

    let before: State
    let after: State

    init(before: State, after: State) {
        self.before = before
        self.after = after
    }

    var overhead: Int {
        let templates = [before.editing.saved, before.editing.draft, after.editing.saved, after.editing.draft]
        return MemoryLayout<State>.stride * 2 + ((try? JSONEncoder().encode(templates).count) ?? 0)
    }

    func problem(in editor: BatchTemplateSession, direction: ReviewHistoryDirection) -> String? {
        let expected = direction == .undo ? after : before
        if editor.editing.hasChanges && editor.editing.differs(from: expected.editing.draft) {
            return "Save or revert the newer template edits first."
        }
        return nil
    }

    func apply(_ direction: ReviewHistoryDirection, to editor: BatchTemplateSession) {
        let state = direction == .undo ? before : after
        editor.editing = state.editing
        editor.origin = state.origin
        editor.reset()
    }
}

extension Workspace {
    func loadBatchTemplate(_ template: CaptionTemplate, origin: BatchTemplateSession.Origin) {
        let previous = batchEditor.initialized ? BatchTemplateLoad.State(batchEditor) : nil
        batchEditor.load(template, origin: origin, details: ingestCreatorDefaults)
        guard let previous, previous.origin != origin || previous.editing.hasChanges
                || previous.editing.differs(from: batchEditor.editing.draft) else { return }
        let change = BatchTemplateLoad(before: previous, after: .init(batchEditor))
        if let history = serverReview?.historyStore {
            let action = history.begin("Load Template", leases: [], targets: [], id: UUID())
            history.finish(action, with: .templateLoad(change))
        } else {
            let action = beginReviewAction("Load Template", leases: [], targets: [])
            reviewUndoHistory.finish(action, with: .templateLoad(change))
        }
    }

    func showBatchTemplate(in window: ReviewWindow, loading: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isQuitting, !hasReviewModal else { return }
        let open: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.isQuitting else { return }
            let session = self.batchEditor
            if let loading {
                loading()
            } else if !session.initialized {
                let current = self.templateLibrary.current
                let starter = IngestMetadataPresets.freelance
                session.load(current, origin: current == starter.template ? .detached(starter.name) : .current,
                             details: self.ingestCreatorDefaults)
            }
            self.captionFocusRequest = nil
            session.window = window
            self.windowCommands(for: window)?.revealDetails?()
        }
        if !deferSelectionMetadataDeparture(window: window, resume: open) { open() }
    }
}
