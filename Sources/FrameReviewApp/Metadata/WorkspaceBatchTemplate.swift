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
    var pairedJPEGTargets: [PhotoCapture] { selected.filter { $0.pairedJPEGMetadataSource != nil } }
    let policy: MetadataWritePolicy
    let readOrder: MetadataReadOrder
    let lookupAllowed: Bool
    let timeZone = TimeZone.current
    let locale = Locale.current
    let calendar = Calendar.current

    enum Scope {
        case selection, editing

        @MainActor func photos(in tab: ReviewTab, surface: ReviewMode) -> [PhotoCapture] {
            switch self {
            case .selection: tab.selectedCaptures(in: surface)
            case .editing: tab.editingTargets(in: surface)
            }
        }
    }
    let scope: Scope

    @MainActor func matches(_ current: ReviewTab?) -> Bool {
        guard current === tab, tab.lease === lease else { return false }
        let photos = scope.photos(in: tab, surface: surface)
        return photos.count == selected.count && Set(photos.map(\.id)) == Set(selected.map(\.id))
            && selected.allSatisfy { tab.byID[$0.id] == $0 }
    }

    @MainActor init?(_ workspace: Workspace, surface: ReviewMode, scope: Scope = .selection) {
        guard let tab = workspace.activeTab, tab.canReviewPhotos, !tab.isLoading else { return nil }
        self.tab = tab
        lease = tab.lease
        self.surface = surface
        self.scope = scope
        selected = scope.photos(in: tab, surface: surface)
        policy = workspace.serverReview?.policy ?? workspace.preferences.metadataWriteMode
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
    let completion = PendingMetadataEdit.Completion()
    var result: BatchTemplateResult? { completion.result }

    @ObservationIgnored fileprivate var effects = BatchTemplateMetadataEffects()
    var preparationError: String? { result?.preparationError }

    func waitForCompletion() async { await completion.task?.value }

    init(total: Int, destination: String) {
        jobID = UUID()
        self.total = total
        self.destination = destination
    }

    var jobStatus: JobStatus {
        JobStatus(id: jobID, workflow: .batchMetadata, phase: stopRequested ? .stopping : (isWriting ? .running : .checking),
                  progress: .init(completed: isWriting ? verified : checked, total: total),
                  destination: destination,
                  message: isWriting ? "Writing metadata." : "Checking the selected photos and \(MetadataReadOrder.Source.sidecar.title) files.",
                  canStop: !stopRequested && verified < total)
    }
}

typealias BatchTemplateReviewError = MetadataPlanningError

extension MetadataTemplatePreparation {
    func batchSequence(start: Int, count: Int) throws -> FilenameSequence? {
        guard requiredVariables.contains("sequence") else { return nil }
        guard count > 0, start >= 0, !start.addingReportingOverflow(count - 1).overflow else {
            throw BatchTemplateReviewError("Enter a valid starting sequence.")
        }
        return FilenameSequence(start: start, digits: 5)
    }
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

    @MainActor func matches(_ tab: ReviewTab?) -> Bool {
        scope == Self(tab: tab, mode: mode)?.scope
    }
}

extension Workspace {
    private func templateInput(matching selection: BatchTemplateSelection?) throws(BatchTemplateReviewError) -> MetadataBatchInput {
        if let selection, !selection.matches(activeTab) {
            throw BatchTemplateReviewError("Check the visible selection and apply the template again.")
        }
        guard let input = MetadataBatchInput(self, surface: selection?.mode ?? activeReviewMode) else {
            throw BatchTemplateReviewError("Open the folder with the selected photos.")
        }
        if input.tab.isRemote {
            guard let server = serverReview, server.tab === input.tab, server.supportsBatchTemplates else {
                throw BatchTemplateReviewError("Update Slug Server to apply templates.")
            }
            guard input.selected.count <= 2000 else { throw BatchTemplateReviewError("Select up to 2,000 photos.") }
            let ids = Set(input.selected.map(\.id))
            if (!server.canSubmitTyping && !ids.isDisjoint(with: server.draftTargets)) ||
                server.unfinishedEdits.contains(where: { !ids.isDisjoint(with: $0.keys) }) {
                throw BatchTemplateReviewError("Apply or discard the selected photos’ pending edits first.")
            }
            for capture in input.selected {
                if let reason = server.markProblem(for: capture, in: input.tab) {
                    throw BatchTemplateReviewError("\(capture.filename). \(reason)")
                }
            }
            return input
        }
        if let issue = batchScopeIssue(input.tab, lease: input.lease, captures: input.selected, submission: .template) { throw issue }
        return input
    }

    func batchTemplateConflict(for selection: BatchTemplateSelection?) -> String? {
        guard let selection else { return nil }
        do { _ = try templateInput(matching: selection) }
        catch { return error.message }
        return nil
    }

    func startBatchTemplate(
        _ template: CaptionTemplate, slug: String = "", sequenceStart: Int = 1,
        matching selection: BatchTemplateSelection? = nil
    ) throws -> BatchTemplateExecution {
        guard !hasReviewModal else { throw BatchTemplateReviewError("Finish the open dialog first.") }
        let input = try templateInput(matching: selection)
        if let error = template.validationError { throw error }
        let preparation = MetadataTemplatePreparation(template)
        if let issue = preparation.inputIssue(slug: slug) { throw BatchTemplateReviewError(issue) }
        let run = MetadataTemplateRun(slug: slug)
        let edit = BatchMetadataEdit.template(preparation, run, sequenceStart: sequenceStart)
        guard !input.selected.isEmpty, edit.hasChanges else {
            throw BatchTemplateReviewError("Select photos and enable the fields to apply.")
        }
        if input.tab.isRemote, let server = serverReview {
            return try server.startBatchTemplate(input: input, preparation: preparation, run: run, sequenceStart: sequenceStart)
        }
        return enqueueMetadataBatch(input: input, targets: input.selected, template: true, edit: edit,
                                    timeZone: run.timeZone)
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
        try await prepareBatchMetadata(.pairedJPEGImport(mode), in: .current,
                                       input: MetadataBatchInput(self, surface: surfaceMode ?? activeReviewMode, scope: .editing))
    }

    func prepareBatchMetadata(
        _ edit: BatchMetadataEdit, in timeZone: TimeZone, input: MetadataBatchInput?,
        baseline: [String: SelectionMetadataBaseline.Target]? = nil, accepted: [PhotoCapture]? = nil,
        stop: @escaping @Sendable () -> Bool = { false }
    ) async throws -> BatchTemplateReview {
        guard let input else { throw BatchTemplateReviewError("Open the folder with the selected photos.") }
        let tab = input.tab
        // A preceding verified mark may have advanced the original capture's revision.
        let selected = accepted ?? input.selected
        let policy = input.policy
        let readOrder = input.readOrder
        let captures: [PhotoCapture]
        let importMode: PairedJPEGMetadataImportMode?
        if case .pairedJPEGImport(let mode) = edit {
            importMode = mode
            captures = input.pairedJPEGTargets
        } else {
            importMode = nil
            captures = selected
        }

        guard !captures.isEmpty, edit.hasChanges else {
            throw BatchTemplateReviewError("Select photos and enable the fields to apply.")
        }
        if accepted == nil, let error = batchScopeIssue(tab, lease: input.lease, captures: captures) { throw error }
        let templatePlaces: MetadataTemplatePlaces?
        var sequence: FilenameSequence?
        if case .template(let preparation, _, let start) = edit {
            sequence = try preparation.batchSequence(start: start, count: captures.count)
            templatePlaces = try await prepareMetadataTemplatePlaces(preparation, for: captures, readOrder: readOrder,
                                                                      lookupAllowed: input.lookupAllowed, stop: stop)
        } else {
            templatePlaces = nil
        }
        if stop() { throw CancellationError() }
        try Task.checkCancellation()
        let plan = try await edit.plan(captures: captures, policy: policy, readOrder: readOrder,
                                       timeZone: timeZone, locale: input.locale, calendar: input.calendar,
                                       baseline: baseline, sequence: sequence, templatePlaces: templatePlaces, stop: stop)
        return BatchTemplateReview(input: input, isTemplate: templatePlaces != nil, importMode: importMode,
                                   targets: plan.targets, locationWarning: plan.warning)
    }

    /// A separately previewed import has not been accepted until this click.
    func applyBatchTemplate(_ review: BatchTemplateReview) throws -> BatchTemplateExecution {
        let tab = review.input.tab
        guard review.input.matches(activeTab),
              review.importMode == nil || reviewMode(for: review.input.surface.window) == review.input.surface else {
            throw BatchTemplateReviewError("The folder or selection changed. Check the selection and try again.")
        }
        let targets = review.targets.map(\.capture)
        if let error = batchScopeIssue(tab, lease: review.lease, captures: targets) { throw error }
        return enqueueMetadataBatch(input: review.input, targets: targets, template: review.isTemplate, reviewed: review.targets)
    }

    /// Apply owns its place in the queue and history before any baseline or GPS read.
    /// Independent GPS/location preparation runs outside the single-writer slot inside `MetadataWorker`.
    func enqueueMetadataBatch(
        input: MetadataBatchInput,
        targets: [PhotoCapture],
        template: Bool,
        edit: BatchMetadataEdit? = nil,
        timeZone: TimeZone? = nil,
        reviewed: [MetadataBatchTarget]? = nil,
        customPrepare: (@Sendable ([PhotoCapture], @escaping @Sendable () -> Bool) async throws -> MetadataPreparedEdit)? = nil
    ) -> BatchTemplateExecution {
        let ids = Set(targets.map(\.id))
        let execution = BatchTemplateExecution(total: targets.count, destination: input.lease.url.path)
        let id = execution.jobID
        let name = template ? "Apply Caption Template" : (targets.count == 1 ? "metadata edit" : "metadata edits on \(targets.count) photos")
        let history = beginReviewAction(name, leases: [input.lease], targets: ids, id: id)
        let command = PendingMetadataEdit(.batch(execution, input.policy), captures: targets)
        let locationResolver = edit != nil ? makeMetadataLocationResolver() : nil
        let effectiveLookup = input.lookupAllowed && preferences.automaticLocationLookupEnabled
        recordJobLog(jobID: id, workflow: .batchMetadata, step: "Started",
                     message: "Checking \(execution.total) selected photos before writing metadata.",
                     affectedPath: execution.destination)
        let hooks = makeMetadataWriteHooks(
            in: input.tab,
            lease: input.lease,
            onPreWrite: { [self] photos in
                prepareMetadataReviewAction(history, captures: photos)
            },
            onPrepared: { [self] _, warning in
                if let warning {
                    recordJobLog(jobID: id, workflow: .batchMetadata, severity: .warning,
                                 step: "Template GPS", message: warning, affectedPath: execution.destination)
                }
            },
            onBatchProgress: { [self] event, plannedTargets in
                await receiveBatchProgress(event, targets: plannedTargets, input: input, execution: execution)
            },
            onFinished: { [self] result, cancelledWhileQueued in
                defer {
                    withExtendedLifetime(input.lease) {}
                    metadataSaves.batchSidecarsReady.subtract(ids)
                }
                finishBatchTemplateMetadata(execution.effects, in: input.tab)
                execution.effects = BatchTemplateMetadataEffects()
                if cancelledWhileQueued || result.preparationError != nil || (result.stopped && !execution.isWriting && result.outcomes.allSatisfy({ $0.status == .unwritten })) {
                    await reportMetadataPreparationFailure(result, workflow: .batchMetadata, destination: input.lease.url)
                } else {
                    await finishMetadataBatch(result, folder: input.lease.url, workflow: .batchMetadata)
                }
            }
        )
        registerMetadataWork(command, history: history, hooks: hooks) { workerHooks in
            metadataSaves.worker.submitEdit(
                jobID: id,
                captures: targets,
                folder: input.lease.url,
                policy: input.policy,
                readOrder: input.readOrder,
                edit: edit,
                locationResolver: locationResolver,
                lookupAllowed: effectiveLookup,
                timeZone: timeZone ?? input.timeZone,
                locale: input.locale,
                calendar: input.calendar,
                reviewed: reviewed,
                customPrepare: customPrepare,
                recorder: history.recorder,
                hooks: workerHooks
            )
        }
        return execution
    }

    func reportMetadataPreparationFailure(
        _ result: MetadataBatch.Result, workflow: JobLogWorkflow, destination: URL
    ) async {
        let files = result.outcomes.flatMap(\.files)
        let events = files.map {
            JobLogEvent(jobID: result.jobID, workflow: workflow, step: "Metadata · unattempted",
                        message: $0.url.lastPathComponent, affectedPath: $0.url.path)
        }
        try? await jobLog.recordReport(events)
        let countsSummary = files.isEmpty ? nil : metadataFileSummary([.unattempted: files.count])
        let detail = [result.preparationError, countsSummary].compactMap { $0 }.joined(separator: "\n")
        showJobOutcome(JobStatus(id: result.jobID, workflow: workflow, phase: result.stopped ? .stopped : .failed,
                                 progress: .init(completed: 0, total: result.outcomes.count),
                                 destination: destination.path, message: detail.isEmpty ? nil : detail))
    }

    private func receiveBatchProgress(
        _ event: MetadataBatch.Progress, targets: [MetadataBatchTarget], input: MetadataBatchInput, execution: BatchTemplateExecution
    ) async {
        switch event {
        case .checked(let count):
            execution.checked = count
        case .writing:
            execution.checked = execution.total
            execution.isWriting = true
            recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: "Writing metadata",
                         message: "Checked all \(execution.total) photos in this attempt.", affectedPath: execution.destination)
        case .committed, .projected: break
        case .verified(let index, let write):
            let target = targets[index]
            var effects = execution.effects
            let current = input.tab.byID[target.capture.id] ?? write.imageOnlyCapture ?? target.capture
            await recordBatchTemplateMetadata(write.snapshot, applying: target.edit, to: current,
                                              needsOrderedRead: target.write.needsOrderedRead || input.readOrder != preferences.metadataReadOrder,
                                              effects: &effects)
            execution.verified += 1
            if execution.verified.isMultiple(of: 16) {
                finishBatchTemplateMetadata(effects, in: input.tab)
                effects = BatchTemplateMetadataEffects()
            }
            execution.effects = effects
        case .failed(let index, let outcome, let error):
            let target = targets[index]
            receiveMetadataFailure(error, outcome: outcome, target: target, id: execution.jobID, lease: input.lease, batch: true)
            if outcome.status == .partial || (error as? MetadataProjectionFailure)?.record.imageOnly == false {
                let current = tabs.lazy.compactMap { $0.byID[target.capture.id] }.first ?? target.capture
                await reconcilePartialMarks(for: current, sidecarSnapshot: nil, readOrder: input.readOrder,
                                            commandID: execution.jobID, in: input.tab)
            }
        }
    }

    func receiveMetadataFailure(_ error: any Error, outcome: MetadataBatch.Outcome, target: MetadataBatchTarget,
                                id: UUID, lease: FolderLease, batch: Bool) {
        let capture = target.capture
        let message: String
        if let failure = error as? MetadataProjectionFailure {
            if failure.canRetry { metadataSaves.retainRecoveryLease(lease, for: failure.record.id) }
            metadataSaves.syncRecoveryMirrors()
            message = failure.detail
            if failure.record.imageOnly { marksStore.setError(message, for: capture.id) }
        } else {
            if let failure = error as? XMPSidecarWriteFailure, failure.intendedVersion != nil,
               outcome.status == .uncertain {
                metadataSaves.retainRecoveryLease(lease, for: id)
                metadataSaves.syncRecoveryMirrors()
                message = InterruptedSidecarWrite.message
            } else {
                message = error.localizedDescription
            }
            marksStore.setError(message, for: capture.id)
        }
        if !batch { reportMetadataSaveIssue(message, at: outcome.affectedFile ?? capture.primary.url, jobID: id) }
    }

    func finishMetadataBatch(
        _ result: MetadataBatch.Result, folder: URL, workflow: JobLogWorkflow, format: MetadataEmbeddingFormat? = nil
    ) async {
        let saved = result.outcomes.count(where: { $0.status == .saved })
        let unchanged = result.outcomes.count(where: { $0.status == .unchanged })
        let issue = result.outcomes.first { $0.status.needsAttention && $0.detail != nil }
        var summary = "\(saved) updated · \(unchanged) unchanged"
        var events: [JobLogEvent] = []
        if !result.isSuccessful {
            var counts: [OperationOutcome: Int] = [:]
            for outcome in result.outcomes {
                for (url, state) in outcome.files {
                    counts[state, default: 0] += 1
                    let detail = url == outcome.affectedFile ? outcome.detail : nil
                    events.append(JobLogEvent(jobID: result.jobID, workflow: workflow,
                                              severity: state == .failed || state == .uncertain ? .warning : .info,
                                              step: (format == nil ? "Metadata · " : "Embed · ") + state.label, message: detail ?? url.lastPathComponent,
                                              affectedPath: url.path))
                }
            }
            summary = metadataFileSummary(counts)
        }
        if let format, result.isSuccessful || result.stopped {
            let untouched = result.outcomes.count - saved - unchanged
            let noun = format.rawValue + (saved == 1 ? "" : "s")
            summary = (result.stopped ? "Embedding stopped. " : "")
                + "\(saved) \(noun) updated, \(unchanged) unchanged, 0 couldn’t be updated."
                + (untouched > 0 ? " \(untouched) not attempted." : "")
        }
        if let issue {
            let name = issue.affectedFile?.lastPathComponent ?? issue.filename
            summary = "\(name). \(issue.detail ?? issue.status.title)\n" + summary
        }
        if !events.isEmpty {
            do { try await jobLog.recordReport(events) }
            catch { summary += "\nCould not record file results. " + error.localizedDescription }
        }
        let status = JobStatus(id: result.jobID, workflow: workflow,
                               phase: result.stopped ? .stopped : result.isSuccessful ? .done : .failed,
                               progress: .init(completed: saved + unchanged, total: result.outcomes.count),
                               destination: issue?.affectedFile?.path ?? folder.path, message: summary)
        showJobOutcome(status)
    }

    private func metadataFileSummary(_ counts: [OperationOutcome: Int]) -> String {
        "\(counts[.verified, default: 0]) saved, \(counts[.failed, default: 0]) failed, "
            + "\(counts[.uncertain, default: 0]) uncertain, \(counts[.unattempted, default: 0]) unattempted."
    }

    enum BatchSubmission {
        case selection(SelectionMetadataSession), template, reviewed
    }

    func batchScopeIssue(
        _ tab: ReviewTab, lease: FolderLease, captures: [PhotoCapture], submission: BatchSubmission = .reviewed
    ) -> BatchTemplateReviewError? {
        guard !isQuitting, tab.lease === lease else {
            return BatchTemplateReviewError("The original folder is no longer available for writing.")
        }
        // A template or import can overlap a pending correction in another window.
        // Only the editor applying its own checks may consume that draft.
        let editor: SelectionMetadataSession?
        let canQueue: Bool
        switch submission {
        case .selection(let session): (editor, canQueue) = (session, true)
        case .template: (editor, canQueue) = (nil, true)
        case .reviewed: (editor, canQueue) = (nil, false)
        }
        if let conflict = pendingMetadataEdit(excluding: editor, matching: Set(captures.map(\.id)).contains) {
            switch conflict {
            case .paste(let paste):
                return BatchTemplateReviewError("\(paste.capture.filename). Apply or discard the pending metadata paste first.")
            case .selection, .remote:
                return BatchTemplateReviewError("Apply or discard the selected photos’ pending edits first.")
            }
        }
        for capture in captures {
            if let problem = metadataWriteProblem(for: capture, in: tab) {
                return BatchTemplateReviewError("\(capture.filename). \(problem)")
            }
            // The writer checks the sidecar against this edit's baseline.
            guard let current = tab.byID[capture.id], capture.matchesEditTarget(current) else {
                return BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
            }
            let blocked = canQueue ? hasUnorderedWrite(for: capture.id) : marksStore.isWriting(capture.id)
            if draftStore.draft(for: capture.id)?.isDirty == true || blocked {
                return BatchTemplateReviewError("\(capture.filename) has unsaved edits or an ongoing write.")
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
    let label: KnownLabel
    let isExplicit: Bool
}
