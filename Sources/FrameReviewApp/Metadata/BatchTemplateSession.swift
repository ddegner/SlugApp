import Foundation
import FrameReviewCore
import Observation

/// One reusable draft follows the photographer, even if a pane is hidden, a tab
/// is closed or a new folder has no selection. Only Apply captures a target.
@MainActor @Observable
final class BatchTemplateSession {
    enum Origin {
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
    var preparation: Task<Void, Never>?
    var execution: BatchTemplateExecution?
    var locationWarning: String?
    var status: String?
    var issues: BatchTemplateResult?

    var busy: Bool { preparation != nil || execution != nil }

    func load(_ saved: CaptionTemplate, origin: Origin, details: CaptionTemplate) {
        guard !busy else { return }
        editing = CaptionTemplateEditSession(saved: saved, details: details)
        self.origin = origin
        initialized = true
        reset()
    }

    func reset() {
        revision = UUID()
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

    func canApply(_ fields: BatchTemplateFields, to selection: BatchTemplateSelection?, in workspace: Workspace) -> Bool {
        guard let selection, selection.scope.count > 0, let tab = workspace.activeTab, tab.canWrite, !tab.isLoading,
              !busy, !workspace.isQuitting, !workspace.hasReviewModal, workspace.batchTemplateConflict(for: selection) == nil,
              !fields.checked.isEmpty, fields.preparation.hasWork,
              fields.templateToApply.validationError == nil,
              fields.preparation.inputIssue(slug: slug) == nil,
              !fields.preparation.requiredVariables.contains("sequence") || sequenceStart != nil,
              !hidden(fields, for: selection).requiresReview(accepted) else { return false }
        return true
    }

    func apply(_ fields: BatchTemplateFields, to selection: BatchTemplateSelection?, in workspace: Workspace) {
        guard let selection, selection.scope == BatchTemplateSelection(tab: workspace.activeTab, mode: selection.mode)?.scope,
              workspace.metadataLayout(for: .batch) == fields.layout, editing.draft == fields.templateToApply,
              workspace.preferences.automaticLocationLookupEnabled == fields.lookupAllowed,
              canApply(fields, to: selection, in: workspace) else { return }
        status = nil
        locationWarning = nil
        issues = nil
        applyingTo = selection
        do {
            let job = try workspace.startBatchTemplate(fields.templateToApply, slug: slug, sequenceStart: sequenceStart ?? 1,
                                                        matching: selection)
            execution = job
            preparation = Task {
                defer {
                    preparation = nil
                    applyingTo = nil
                    execution = nil
                }
                await job.waitForCompletion()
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
                if selection.scope == BatchTemplateSelection(tab: workspace.activeTab, mode: selection.mode)?.scope {
                    locationWarning = result.locationWarning
                }
            }
        } catch {
            applyingTo = nil
            status = error.localizedDescription
        }
    }
}

extension Workspace {
    func showBatchTemplate(in window: ReviewWindow, loading: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isQuitting, !hasReviewModal else { return }
        let open: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.isQuitting else { return }
            let session = self.batchEditor
            if let loading {
                guard !session.busy else { return }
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
