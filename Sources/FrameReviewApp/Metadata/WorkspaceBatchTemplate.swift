import Foundation
import FrameReviewCore
import Observation
import os

/// The selection can change as soon as Apply returns, even before the first read.
struct MetadataBatchInput {
    let tab: ReviewTab
    let lease: FolderLease
    let surface: ReviewMode
    let selected: [PhotoCapture]
    let policy: MetadataWritePolicy
    let readOrder: MetadataReadOrder
    let lookupAllowed: Bool
    let timeZone = TimeZone.current
    let locale = Locale.current
    let calendar = Calendar.current

    @MainActor init?(_ workspace: Workspace, surface: ReviewMode) {
        guard let tab = workspace.activeTab, tab.canReviewPhotos, !tab.isLoading else { return nil }
        self.tab = tab
        lease = tab.lease
        self.surface = surface
        selected = tab.selectedCaptures(in: surface)
        policy = workspace.preferences.metadataWriteMode
        readOrder = workspace.preferences.metadataReadOrder
        lookupAllowed = workspace.preferences.automaticLocationLookupEnabled
    }
}

struct BatchTemplateReview {
    typealias Target = MetadataBatchTarget
    let input: MetadataBatchInput
    var lease: FolderLease { input.lease }
    var selection: [String] { input.selected.map(\.id) }
    let isTemplate: Bool
    let importMode: PairedJPEGMetadataImportMode?
    let targets: [Target]
    let locationWarning: String?
}

@MainActor @Observable
final class BatchTemplateExecution {
    let jobID: UUID
    let total: Int
    let destination: String
    var checked = 0
    var verified = 0
    var isWriting = false
    @ObservationIgnored private let stop = OSAllocatedUnfairLock(initialState: false)
    var stopRequested = false { didSet { stop.withLock { [stopRequested] in $0 = stopRequested } } }
    nonisolated func shouldStop() -> Bool { stop.withLock { $0 } }
    var result: BatchTemplateResult?
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    @ObservationIgnored fileprivate var effects = BatchTemplateMetadataEffects()
    var preparationError: String?

    func waitForCompletion() async { await task?.value }

    init(total: Int, destination: String) {
        jobID = UUID()
        self.total = total
        self.destination = destination
    }

    var jobStatus: JobStatus {
        JobStatus(id: jobID, workflow: .batchMetadata, phase: stopRequested ? .stopping : (isWriting ? .running : .checking),
                  progress: .init(completed: isWriting ? verified : checked, total: total),
                  destination: destination,
                  message: isWriting ? "Writing and verifying metadata." : "Checking the selected frames and sidecars.",
                  canStop: !stopRequested && verified < total)
    }
}

struct BatchTemplateReviewError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The sidebar follows the visible selection until Apply. A tab or lease change must
/// invalidate the click even when the replacement selection contains as many photos.
struct BatchTemplateSelection: Equatable {
    let scope: SelectionMetadataScope
    let mode: ReviewMode
    let folder: URL

    @MainActor init?(tab: ReviewTab?, mode: ReviewMode = .grid) {
        guard let tab, tab.canReviewPhotos else { return nil }
        self.mode = mode
        let visible = tab.selectedIDs(in: mode)
        scope = SelectionMetadataScope(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), captureIDs: visible)
        folder = tab.lease.url
    }
}

extension Workspace {
    func startBatchTemplate(
        _ template: CaptionTemplate, slug: String = "", sequenceStart: Int = 1,
        matching selection: BatchTemplateSelection? = nil
    ) throws -> BatchTemplateExecution {
        if let selection {
            guard !hasReviewModal, selection.scope == BatchTemplateSelection(tab: activeTab, mode: selection.mode)?.scope else {
                throw BatchTemplateReviewError("Check the visible selection and apply the template again.")
            }
            if let conflict = batchTemplateConflict(for: selection) { throw BatchTemplateReviewError(conflict) }
        }
        guard let input = MetadataBatchInput(self, surface: selection?.mode ?? activeReviewMode) else {
            throw BatchTemplateReviewError("Open the folder with the selected frames.")
        }
        if let issue = batchScopeIssue(input.tab, lease: input.lease, captures: input.selected, acceptingSelection: true) { throw issue }
        if let error = template.validationError { throw error }
        let preparation = MetadataTemplatePreparation(template)
        if let issue = preparation.inputIssue(slug: slug) { throw BatchTemplateReviewError(issue) }
        let run = MetadataTemplateRun(slug: slug)
        let edit = BatchMetadataEdit.template(preparation, run, sequenceStart: sequenceStart)
        return enqueueMetadataBatch(input: input, targets: input.selected, template: true) { photos, execution in
            try await self.prepareBatchMetadata(edit, in: run.timeZone, input: input, accepted: photos, stop: execution.shouldStop)
        }
    }

    func prepareBatchTemplate(
        _ template: CaptionTemplate, slug: String = "", sequenceStart: Int = 1, surfaceMode: ReviewMode? = nil,
        input: MetadataBatchInput? = nil
    ) async throws -> BatchTemplateReview {
        if let error = template.validationError { throw error }
        let preparation = MetadataTemplatePreparation(template)
        if let issue = preparation.inputIssue(slug: slug) { throw BatchTemplateReviewError(issue) }
        let run = MetadataTemplateRun(slug: slug)
        let edit = BatchMetadataEdit.template(preparation, run, sequenceStart: sequenceStart)
        return try await prepareBatchMetadata(edit, in: run.timeZone, input: input ?? MetadataBatchInput(self, surface: surfaceMode ?? activeReviewMode))
    }

    func preparePairedJPEGMetadataImport(_ mode: PairedJPEGMetadataImportMode, surfaceMode: ReviewMode? = nil) async throws -> BatchTemplateReview {
        try await prepareBatchMetadata(.pairedJPEGImport(mode), in: .current, input: MetadataBatchInput(self, surface: surfaceMode ?? activeReviewMode))
    }

    func prepareBatchMetadata(
        _ edit: BatchMetadataEdit, in timeZone: TimeZone, input: MetadataBatchInput?,
        baseline: [String: SelectionMetadataBaseline.Target]? = nil, accepted: [PhotoCapture]? = nil,
        stop: @Sendable () -> Bool = { false }
    ) async throws -> BatchTemplateReview {
        guard let input else { throw BatchTemplateReviewError("Open the folder with the selected frames.") }
        let tab = input.tab
        // A preceding verified mark may have advanced the original capture's revision.
        let selected = accepted ?? input.selected
        let policy = input.policy
        let readOrder = input.readOrder
        let captures: [PhotoCapture]
        let importMode: PairedJPEGMetadataImportMode?
        if case .pairedJPEGImport(let mode) = edit {
            importMode = mode
            captures = selected.filter(\.canImportPairedJPEGMetadata)
        } else {
            importMode = nil
            captures = selected
        }

        guard !captures.isEmpty, edit.hasChanges else {
            throw BatchTemplateReviewError("Select frames and enable the fields to apply.")
        }
        if accepted == nil, let error = batchScopeIssue(tab, lease: input.lease, captures: captures) { throw error }
        let templatePlaces: MetadataTemplatePlaces?
        var sequence: FilenameSequence?
        if case .template(let preparation, _, let start) = edit {
            if preparation.requiredVariables.contains("sequence") {
                let (_, overflow) = start.addingReportingOverflow(captures.count - 1)
                guard start >= 0, !overflow else { throw BatchTemplateReviewError("Enter a valid starting sequence.") }
                sequence = FilenameSequence(start: start, digits: 5)
            }
            templatePlaces = try await prepareMetadataTemplatePlaces(preparation, for: captures, readOrder: readOrder,
                                                                      lookupAllowed: input.lookupAllowed)
        } else {
            templatePlaces = nil
        }
        let plan = try await edit.plan(captures: captures, policy: policy, readOrder: readOrder,
                                       timeZone: timeZone, locale: input.locale, calendar: input.calendar,
                                       baseline: baseline, sequence: sequence, templatePlaces: templatePlaces, stop: stop)
        return BatchTemplateReview(input: input, isTemplate: templatePlaces != nil, importMode: importMode,
                                   targets: plan.targets, locationWarning: plan.warning)
    }

    /// A separately previewed import has not been accepted until this click.
    func applyBatchTemplate(_ review: BatchTemplateReview) throws -> BatchTemplateExecution {
        let tab = review.input.tab
        guard activeTab === tab, tab.selectedIDs(in: review.input.surface) == Set(review.selection) else {
            throw BatchTemplateReviewError("The folder or selection changed. Check the selection and try again.")
        }
        let targets = review.targets.map(\.capture)
        if let error = batchScopeIssue(tab, lease: review.lease, captures: targets) { throw error }
        return enqueueMetadataBatch(input: review.input, targets: targets, template: review.isTemplate, reviewed: true) { _, _ in review }
    }

    /// Apply owns its place in the queue and history before any baseline or GPS read.
    func enqueueMetadataBatch(
        input: MetadataBatchInput, targets: [PhotoCapture], template: Bool, reviewed: Bool = false,
        prepare: @escaping @MainActor ([PhotoCapture], BatchTemplateExecution) async throws -> BatchTemplateReview
    ) -> BatchTemplateExecution {
        let ids = Set(targets.map(\.id))
        let execution = BatchTemplateExecution(total: targets.count, destination: input.lease.url.path)
        let id = execution.jobID
        let batch = MetadataBatchJournal(root: batchUndoRoot, folder: input.lease.url, id: id)
        let recorder = MetadataChangeRecorder(budget: reviewUndoHistory.budget, batch: batch)
        let name = template ? "Apply Caption Template" : (targets.count == 1 ? "metadata edit" : "metadata edits on \(targets.count) photos")
        let history = beginReviewAction(name, leases: [input.lease], targets: ids, recorder: recorder, id: id)
        execution.task = enqueueMetadata(.batch(execution, input.policy), captures: targets) { [self] photos in
            defer { metadataSaves.batchSidecarsReady.subtract(ids) }
            recordJobLog(jobID: id, workflow: .batchMetadata, step: "Started",
                         message: "Checking \(execution.total) selected frames before writing metadata.",
                         affectedPath: execution.destination)
            do {
                if execution.stopRequested { throw CancellationError() }
                for photo in photos { try requireMetadataDestinations(for: photo, policy: input.policy) }
                let review = try await prepare(photos, execution)
                prepareMetadataReviewAction(history, captures: photos)
                if let warning = review.locationWarning {
                    recordJobLog(jobID: id, workflow: .batchMetadata, severity: .warning,
                                 step: "Template GPS", message: warning, affectedPath: execution.destination)
                }
                let writer = metadataWriter(in: input.tab, lease: input.lease, recordingChanges: recorder)
                let job = MetadataBatch(targets: review.targets, reviewed: reviewed, writer: writer)
                let result = try await job.run(locationWarning: review.locationWarning, stopped: execution.shouldStop) { event in
                    await self.receiveBatchProgress(event, review: review, execution: execution)
                }
                finishBatchTemplateMetadata(execution.effects, in: input.tab)
                execution.effects = BatchTemplateMetadataEffects()
                finishMetadataReviewAction(history, succeeded: result.isSuccessful)
                await finishMetadataBatch(result, targets: review.targets, journal: batch, workflow: .batchMetadata)
                execution.result = result
            } catch {
                finishMetadataReviewAction(history, succeeded: false)
                let stopped = error is CancellationError
                let reason = stopped ? "Stopped before writing." : error.localizedDescription
                execution.preparationError = reason
                execution.result = BatchTemplateResult(jobID: id, locationWarning: nil,
                                                       outcomes: photos.map { .init($0, .unwritten) }, stopped: stopped)
                await reportMetadataPreparationFailure(error, captures: photos, policy: input.policy,
                                                       jobID: id, workflow: .batchMetadata, destination: input.lease.url)
            }
        }
        return execution
    }

    func reportMetadataPreparationFailure(
        _ error: any Error, captures: [PhotoCapture], policy: MetadataWritePolicy,
        jobID: UUID, workflow: JobLogWorkflow, destination: URL
    ) async {
        let stopped = error is CancellationError
        let files = captures.flatMap { capture in
            (policy.writesSidecar ? [capture.sidecar] : []) + policy.projectionTargets(in: capture).map(\.url)
        }
        let events = files.map {
            JobLogEvent(jobID: jobID, workflow: workflow, step: "Metadata · unattempted",
                        message: $0.lastPathComponent, affectedPath: $0.path)
        }
        try? await jobLog.recordRecovery(events)
        let message = stopped ? "Stopped before writing." : error.localizedDescription
        showJobOutcome(JobStatus(id: jobID, workflow: workflow, phase: stopped ? .stopped : .failed,
                                 destination: destination.path, message: message))
    }

    private func receiveBatchProgress(
        _ event: MetadataBatch.Progress, review: BatchTemplateReview, execution: BatchTemplateExecution
    ) async {
        switch event {
        case .checked(let count):
            execution.checked = count
        case .writing:
            execution.checked = execution.total
            execution.isWriting = true
            recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: "Writing metadata",
                         message: "Checked all \(execution.total) frames in this attempt.", affectedPath: execution.destination)
        case .committed, .projected: break
        case .verified(let index, let write):
            let target = review.targets[index]
            marksStore.verified(target.patch, for: target.capture.id)
            var effects = execution.effects
            await recordBatchTemplateMetadata(write.snapshot, applying: target.patch,
                                              to: write.imageOnlyCapture ?? target.capture, effects: &effects)
            execution.verified += 1
            if execution.verified.isMultiple(of: 16) {
                finishBatchTemplateMetadata(effects, in: review.input.tab)
                effects = BatchTemplateMetadataEffects()
            }
            execution.effects = effects
        case .failed(let index, let error):
            receiveMetadataFailure(error, target: review.targets[index], id: execution.jobID, lease: review.lease, batch: true)
        }
    }

    func receiveMetadataFailure(_ error: any Error, target: MetadataBatchTarget, id: UUID, lease: FolderLease, batch: Bool) {
        let capture = target.capture
        if let failure = error as? MetadataProjectionOutcome.Failure {
            receiveEmbeddingFailure(failure, batch: batch)
            if failure.stopped { return }
            cancelMetadataAutosave(for: capture.id)
        } else if let failure = error as? XMPSidecarWriteFailure, failure.publication == .uncertain,
                  let intended = failure.intendedVersion {
            metadataSaves.interruptedSidecars[capture.id] = InterruptedSidecarWrite(
                id: id, folder: lease.url, capture: capture, intendedVersion: intended, writtenDraftValue: nil, batch: batch
            )
            cancelMetadataAutosave(for: capture.id)
            marksStore.setError(InterruptedSidecarWrite.message, for: capture.id, failedWrite: target.patch)
            if !batch { reportMetadataSaveIssue(InterruptedSidecarWrite.message, at: capture.sidecar, jobID: id) }
            return
        }
        let message = error is MetadataProjectionOutcome.Failure ? marksStore.error(for: capture.id) : error.localizedDescription
        marksStore.setError(message, for: capture.id, failedWrite: target.patch)
        if !batch, !(error is MetadataProjectionOutcome.Failure) {
            reportMetadataSaveIssue(error.localizedDescription, at: target.write.destinationURLs.first ?? capture.primary.url, jobID: id)
        }
    }

    func recoverInterruptedMetadataBatches(in tab: ReviewTab, lease: FolderLease) async throws {
        for batch in try await metadata.pendingBatches(root: batchUndoRoot, folder: lease.url) {
            guard tab.lease === lease, !isQuitting else { return }
            guard !metadataSaves.acceptedEdits.contains(where: { $0.id == batch.id }) else { continue }
            guard recoveringMetadataBatchIDs.insert(batch.id).inserted else { continue }
            defer { recoveringMetadataBatchIDs.remove(batch.id) }
            let previous = await jobLog.snapshot(matching: .init(jobID: batch.id))
            let finished = ["Interrupted template", "Interrupted metadata batch", JobStatus.Phase.done.title, JobStatus.Phase.stopped.title, JobStatus.Phase.failed.title]
            let workflow: JobLogWorkflow = previous.entries.first?.workflow ?? .batchMetadata
            if !previous.entries.contains(where: { finished.contains($0.step) }) {
                let results = try await metadata.inspectBatch(batch)
                guard tab.lease === lease, !isQuitting else { return }
                let reported = Set(previous.entries.filter {
                    $0.step.hasPrefix("Template · ") || $0.step.hasPrefix("Metadata · ")
                }.compactMap(\.affectedPath))
                var events = results.compactMap { result -> JobLogEvent? in
                    guard !reported.contains(result.url.path) else { return nil }
                    return JobLogEvent(jobID: batch.id, workflow: workflow,
                                       severity: result.outcome == .uncertain || result.outcome == .failed ? .warning : .info,
                                       step: "Metadata · " + result.outcome.rawValue, message: result.detail,
                                       affectedPath: result.url.path)
                }
                let counts = Dictionary(grouping: results, by: \.outcome).mapValues(\.count)
                let message = metadataFileSummary(counts)
                let event = JobLogEvent(jobID: batch.id, workflow: workflow, severity: .error,
                                        step: "Interrupted metadata batch", message: message,
                                        affectedPath: lease.url.path, id: batch.id, attention: .untilAcknowledged)
                events.append(event)
                try Task.checkCancellation()
                try await jobLog.recordRecovery(events)
                guard await jobLog.recorded(event) else { continue }
            }
            try await metadata.finishBatch(batch)
        }
    }

    func finishMetadataBatch(
        _ result: MetadataBatch.Result, targets: [MetadataBatchTarget], journal: MetadataBatchJournal, workflow: JobLogWorkflow
    ) async {
        let saved = result.outcomes.count(where: { $0.status == .saved })
        let unchanged = result.outcomes.count(where: { $0.status == .unchanged })
        let issue = result.outcomes.first { $0.status.needsAttention && $0.detail != nil }
        var summary = "\(saved) updated · \(unchanged) unchanged"
        var events: [JobLogEvent] = []
        if !result.isSuccessful {
            var counts: [OperationOutcome: Int] = [:]
            for (target, outcome) in zip(targets, result.outcomes) {
                for (url, state) in outcome.files(in: target.write) {
                    counts[state, default: 0] += 1
                    let detail = url == outcome.affectedFile ? outcome.detail : nil
                    events.append(JobLogEvent(jobID: result.jobID, workflow: workflow,
                                              severity: state == .failed || state == .uncertain ? .warning : .info,
                                              step: "Metadata · " + state.rawValue, message: detail ?? url.lastPathComponent,
                                              affectedPath: url.path))
                }
            }
            summary = metadataFileSummary(counts)
        }
        if let issue {
            let name = issue.affectedFile?.lastPathComponent ?? issue.filename
            summary = "\(name). \(issue.detail ?? issue.status.title)\n" + summary
        }
        var pending: String?
        do {
            // A durable terminal event authorizes journal cleanup on relaunch.
            // Record the file rows first, outside the bounded progress buffer.
            try await jobLog.recordRecovery(events)
        } catch {
            pending = "File results pending"
            summary += "\nCould not record file results. " + error.localizedDescription
        }
        let status = JobStatus(id: result.jobID, workflow: workflow,
                               phase: result.stopped ? .stopped : (result.isSuccessful ? .done : .failed),
                               progress: .init(completed: saved + unchanged, total: result.outcomes.count),
                               destination: issue?.affectedFile?.path ?? journal.folder.path, message: summary)
        let event = showJobOutcome(status, logStep: pending)
        guard pending == nil, await jobLog.recorded(event) else { return }
        do { try await metadata.finishBatch(journal) }
        catch {
            recordJobLog(jobID: result.jobID, workflow: workflow, severity: .warning,
                         step: "Metadata receipt cleanup", message: error.localizedDescription,
                         affectedPath: journal.folder.path, attention: .untilAcknowledged)
        }
    }

    private func metadataFileSummary(_ counts: [OperationOutcome: Int]) -> String {
        "\(counts[.verified, default: 0]) verified, \(counts[.failed, default: 0]) failed, "
            + "\(counts[.uncertain, default: 0]) uncertain, \(counts[.unattempted, default: 0]) unattempted."
    }

    func batchScopeIssue(
        _ tab: ReviewTab, lease: FolderLease, captures: [PhotoCapture], acceptingSelection: Bool = false
    ) -> BatchTemplateReviewError? {
        guard !isQuitting, tab.lease === lease, tab.canReviewPhotos, tab.canWrite else {
            return BatchTemplateReviewError("The original folder is no longer available for writing.")
        }
        if metadataSaves.recoveryTasks[tab.id] != nil { return BatchTemplateReviewError(Self.metadataInspectionMessage) }
        for capture in captures {
            // The writer checks the sidecar against this edit's baseline.
            guard let current = tab.byID[capture.id], MetadataAutosave.matches(capture, current) else {
                return BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
            }
            if metadataSaves.interruptedSidecars[capture.id] != nil {
                return BatchTemplateReviewError("\(capture.filename). \(InterruptedSidecarWrite.message)")
            }
            if let block = imageOnlyRecoveryBlock(for: capture) { return BatchTemplateReviewError(block) }
            if let block = transferBlock(for: capture) { return BatchTemplateReviewError("\(capture.filename). \(block)") }
            if capture.hasAmbiguousCompanions || draftStore.draft(for: capture.id)?.isDirty == true || hasPendingEditorialPaste(for: capture.id)
                || pendingTrashCaptureIDs.contains(capture.id) || (marksStore.isWriting(capture.id) && !(acceptingSelection && metadataSaves.hasAdmission(for: capture.id))) {
                return BatchTemplateReviewError("\(capture.filename) has unsaved edits, an ongoing write, or ambiguous companions.")
            }
        }
        return nil
    }
}

struct BatchTemplateMetadataEffects {
    var ratings: [String: Int] = [:]
    var labels: [String: WrittenReviewLabel] = [:]
    var tags: [String: Bool?] = [:]
}

struct WrittenReviewLabel {
    let value: String?
    let isExplicit: Bool
}
