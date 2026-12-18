import Foundation
import FrameReviewCore
import Observation

enum BatchMetadataEdit {
    case template(CaptionTemplate, MetadataTemplatePreparation, MetadataTemplateRun, sequenceStart: Int)
    case fields(XMPPatch)
    case editorialPaste(EditorialMetadataSnapshot, fields: XMPPatch)
    case pairedJPEGImport(PairedJPEGMetadataImportMode)

    var template: CaptionTemplate? {
        if case let .template(template, _, _, _) = self { return template }
        return nil
    }

    var patch: XMPPatch {
        switch self {
        case .template(_, let preparation, _, _): preparation.patch
        case .fields(let patch), .editorialPaste(_, let patch): patch
        case .pairedJPEGImport: XMPPatch()
        }
    }

    var hasChanges: Bool {
        switch self {
        case .pairedJPEGImport: true
        case .template(_, let preparation, _, _): preparation.hasWork
        case .fields, .editorialPaste: patch != XMPPatch()
        }
    }
}

struct BatchTemplateReview {
    struct Target {
        let capture: PhotoCapture
        let write: CaptureMetadataWritePlan
        let jpegImport: PairedJPEGMetadataImportPlan?
        let templatePatch: XMPPatch?

        init(capture: PhotoCapture, write: CaptureMetadataWritePlan, jpegImport: PairedJPEGMetadataImportPlan? = nil,
             templatePatch: XMPPatch? = nil) {
            self.capture = capture
            self.write = write
            self.jpegImport = jpegImport
            self.templatePatch = templatePatch
        }

        var authoredPatch: XMPPatch? { jpegImport?.patch ?? templatePatch }
    }

    let tabID: UUID
    let lease: FolderLease
    let surface: ReviewMode
    let selection: [String]
    let edit: BatchMetadataEdit
    let timeZone: TimeZone
    let locale: Locale
    let calendar: Calendar
    let policy: MetadataWritePolicy
    let readOrder: MetadataReadOrder
    let targets: [Target]
    let templatePlaces: MetadataTemplatePlaces?
    let templateNumbers: [String: String]
    let locationWarning: String?

    var template: CaptionTemplate? { edit.template }
}

struct BatchTemplateResult {
    struct Outcome: Identifiable {
        enum Status: String, CaseIterable {
            case saved = "Saved"
            case unchanged = "Unchanged"
            case conflict = "Conflict"
            case failed = "Failed"
            case unwritten = "Unwritten"
            case uncertain = "Verify Manually"
            case partial = "Sidecar Saved"

            var needsAttention: Bool { self != .saved && self != .unchanged }

            var mayReviewAgain: Bool {
                self == .failed || self == .conflict || self == .unwritten
            }
        }

        let id: String
        let filename: String
        let status: Status
        let detail: String?

        init(_ capture: PhotoCapture, _ status: Status, _ detail: String? = nil) {
            id = capture.id
            filename = capture.filename
            self.status = status
            self.detail = detail
        }
    }

    let jobID: UUID
    let review: BatchTemplateReview
    let outcomes: [Outcome]
    let history: ReviewHistoryAction

    var isSuccessful: Bool { !outcomes.contains { $0.status.needsAttention } }

    var retryableIDs: Set<String> {
        guard review.template == nil else { return [] }
        return Set(outcomes.lazy.filter { $0.status.mayReviewAgain }.map(\.id))
    }
}

@MainActor @Observable
final class BatchTemplateExecution {
    let jobID: UUID
    let total: Int
    let destination: String
    private let previousVerified: Int
    private let scopeTotal: Int
    var checked = 0
    var processed = 0
    var verified = 0
    var isWriting = false
    var result: BatchTemplateResult?

    init(review: BatchTemplateReview, prior: BatchTemplateResult?) {
        let targetCount = review.targets.count
        jobID = prior?.jobID ?? UUID()
        total = targetCount
        destination = review.lease.url.path
        previousVerified = prior?.outcomes.count(where: { !$0.status.needsAttention }) ?? 0
        scopeTotal = prior?.outcomes.count ?? targetCount
    }

    var jobStatus: JobStatus {
        JobStatus(id: jobID, workflow: .batchMetadata, phase: isWriting ? .running : .checking,
                  progress: isWriting ? .init(completed: previousVerified + processed, total: scopeTotal)
                      : .init(completed: checked, total: total),
                  destination: destination,
                  message: isWriting ? "Writing and verifying metadata." : "Checking the selected frames and sidecars.")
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
    ) async throws -> BatchTemplateExecution {
        func checkSelection() throws {
            guard let selection else { return }
            guard !hasReviewModal, selection.scope == BatchTemplateSelection(tab: activeTab, mode: selection.mode)?.scope else {
                throw BatchTemplateReviewError("Check the visible selection and apply the template again.")
            }
            if let conflict = batchTemplateConflict(for: selection) { throw BatchTemplateReviewError(conflict) }
        }
        try checkSelection()
        let review = try await prepareBatchTemplate(template, slug: slug, sequenceStart: sequenceStart, surfaceMode: selection?.mode)
        try Task.checkCancellation()
        try checkSelection()
        return try applyBatchTemplate(review)
    }

    func prepareBatchTemplate(
        _ template: CaptionTemplate, slug: String = "", sequenceStart: Int = 1, surfaceMode: ReviewMode? = nil
    ) async throws -> BatchTemplateReview {
        if let error = template.validationError { throw error }
        let preparation = MetadataTemplatePreparation(template)
        if let issue = preparation.inputIssue(slug: slug) { throw BatchTemplateReviewError(issue) }
        let run = MetadataTemplateRun(slug: slug)
        let edit = BatchMetadataEdit.template(template, preparation, run, sequenceStart: sequenceStart)
        return try await prepareBatchMetadata(edit, in: run.timeZone, retrying: nil, surfaceMode: surfaceMode)
    }

    func preparePairedJPEGMetadataImport(_ mode: PairedJPEGMetadataImportMode, surfaceMode: ReviewMode? = nil) async throws -> BatchTemplateReview {
        try await prepareBatchMetadata(.pairedJPEGImport(mode), in: .current, retrying: nil, surfaceMode: surfaceMode)
    }

    func startSelectionMetadataBatch(
        _ edit: BatchMetadataEdit, scope: SelectionMetadataScope, mode: ReviewMode,
        baseline: [String: SelectionMetadataBaseline.Target], retrying prior: BatchTemplateResult?
    ) async throws -> BatchTemplateExecution {
        guard selectionMetadataScope(in: mode) == scope else {
            throw BatchTemplateReviewError("The visible selection changed. Return to the original selection to save these edits.")
        }
        let review = try await prepareBatchMetadata(edit, in: .current, baseline: baseline, retrying: prior, surfaceMode: mode)
        try Task.checkCancellation()
        guard selectionMetadataScope(in: mode) == scope else {
            throw BatchTemplateReviewError("The visible selection changed. Return to the original selection to save these edits.")
        }
        return try applyBatchTemplate(review, merging: prior)
    }

    private func prepareBatchMetadata(
        _ proposedEdit: BatchMetadataEdit, in proposedTimeZone: TimeZone,
        baseline: [String: SelectionMetadataBaseline.Target]? = nil,
        retrying prior: BatchTemplateResult?, surfaceMode: ReviewMode? = nil
    ) async throws -> BatchTemplateReview {
        guard let tab = activeTab else { throw BatchTemplateReviewError("Open the folder with the selected frames.") }
        let lease = tab.lease
        let surface = surfaceMode ?? activeReviewMode
        let selected = tab.selectedCaptures(in: surface)
        let selection = selected.map(\.id)
        let captures: [PhotoCapture]
        let timeZone: TimeZone
        let locale: Locale
        let calendar: Calendar
        let edit: BatchMetadataEdit
        let policy: MetadataWritePolicy
        let readOrder = prior?.review.readOrder ?? preferences.metadataReadOrder

        if let prior {
            guard tab.id == prior.review.tabID, lease === prior.review.lease else {
                throw BatchTemplateReviewError("Return to the folder to retry the unwritten files.")
            }
            let retryIDs = prior.retryableIDs
            captures = selected.filter { retryIDs.contains($0.id) }
            guard captures.count == retryIDs.count else {
                throw BatchTemplateReviewError("Select the unwritten files in view to retry them.")
            }
            timeZone = prior.review.timeZone
            locale = prior.review.locale
            calendar = prior.review.calendar
            edit = prior.review.edit
            policy = prior.review.policy
        } else {
            if case .pairedJPEGImport = proposedEdit {
                captures = selected.filter(\.canImportPairedJPEGMetadata)
            } else {
                captures = selected
            }
            timeZone = proposedTimeZone
            locale = .current
            calendar = .current
            edit = proposedEdit
            policy = preferences.metadataWriteMode
        }

        guard !captures.isEmpty, edit.hasChanges else {
            throw BatchTemplateReviewError("Select frames and enable the fields to apply.")
        }
        if let error = batchScopeIssue(tab, lease: lease, surface: surface, selection: selection, captures: captures) { throw error }
        let changed = try await Self.batchChangedGroups(captures)
        if let capture = captures.first(where: { changed.contains($0.id) }) {
            throw BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
        }
        let templatePlaces: MetadataTemplatePlaces?
        var templateNumbers: [String: String] = prior?.review.templateNumbers ?? [:]
        if case .template(_, let preparation, _, let start) = edit {
            if prior == nil, preparation.requiredVariables.contains("sequence") {
                let sequence = FilenameSequence(start: start, digits: 5)
                let (_, overflow) = start.addingReportingOverflow(captures.count - 1)
                guard start >= 0, !overflow else { throw BatchTemplateReviewError("Enter a valid starting sequence.") }
                for (offset, capture) in captures.enumerated() {
                    templateNumbers[capture.id] = try sequence.number(at: offset)
                }
            }
            templatePlaces = try await prepareMetadataTemplatePlaces(preparation, for: captures, retaining: prior?.review.templatePlaces, readOrder: readOrder)
        } else {
            templatePlaces = nil
        }
        let planner = XMPStore(qos: .utility)
        var targets: [BatchTemplateReview.Target] = []
        var locationSummary = IngestLocationSummary()
        var locationWarnings = TemplateLocationWarnings()
        targets.reserveCapacity(captures.count)
        for capture in captures {
            try Task.checkCancellation()
            do {
                let expected = baseline?[capture.id]
                if baseline != nil, expected?.capture != capture { throw XMPStoreError.sourceChanged }
                switch edit {
                case .editorialPaste(let snapshot, let fields):
                    let write = try await planner.planCaptureEditorialPaste(
                        snapshot, fields: fields, to: capture, policy: policy,
                        expectedSidecarVersion: expected?.version, readOrder: readOrder
                    )
                    targets.append(.init(capture: capture, write: write))
                case .pairedJPEGImport(let mode):
                    let result = try await planner.planPairedJPEGMetadataImport(mode, to: capture, policy: policy)
                    targets.append(.init(capture: capture, write: result.write, jpegImport: result))
                case .template(_, var preparation, let run, _):
                    preparation.readOrder = readOrder
                    let prepared = try preparation.prepare(capture, run: run, sequence: templateNumbers[capture.id],
                                                           report: templatePlaces?.reports[capture.id], locations: templatePlaces?.results,
                                                           summary: &locationSummary)
                    let patch = prepared.patch ?? XMPPatch()
                    let write = try await planner.planCaptureWrite(
                        patch, to: capture, policy: policy, fixedDateTimeZone: timeZone,
                        locale: locale, calendar: calendar, expectedSidecarVersion: expected?.version, readOrder: readOrder
                    )
                    targets.append(.init(capture: capture, write: write, templatePatch: patch))
                    locationWarnings.record(prepared.unresolved)
                case .fields:
                    let write = try await planner.planCaptureWrite(
                        edit.patch, to: capture, policy: policy, fixedDateTimeZone: timeZone,
                        locale: locale, calendar: calendar, expectedSidecarVersion: expected?.version, readOrder: readOrder
                    )
                    targets.append(.init(capture: capture, write: write))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        if let error = batchScopeIssue(tab, lease: lease, surface: surface, selection: selection, captures: captures) { throw error }
        return BatchTemplateReview(tabID: tab.id, lease: lease, surface: surface, selection: selection, edit: edit,
                                   timeZone: timeZone, locale: locale, calendar: calendar, policy: policy,
                                   readOrder: readOrder, targets: targets,
                                   templatePlaces: templatePlaces, templateNumbers: templateNumbers,
                                   locationWarning: locationWarnings.message(lookupAllowed: templatePlaces?.lookupAllowed == true,
                                                                             results: templatePlaces?.results))
    }

    func applyBatchTemplate(
        _ review: BatchTemplateReview, merging prior: BatchTemplateResult? = nil
    ) throws -> BatchTemplateExecution {
        guard let tab = activeTab, tab.id == review.tabID else {
            throw BatchTemplateReviewError("The folder changed. Check the selection and try again.")
        }
        let captures = review.targets.map(\.capture)
        if let error = batchScopeIssue(tab, lease: review.lease, surface: review.surface, selection: review.selection, captures: captures) { throw error }
        let ids = Set(captures.map(\.id))
        if let prior, (ids != prior.retryableIDs || review.tabID != prior.review.tabID || review.lease !== prior.review.lease) {
            throw BatchTemplateReviewError("The retry must include only the unwritten files.")
        }
        let execution = BatchTemplateExecution(review: review, prior: prior)
        let history: ReviewHistoryAction
        if let prior {
            let original = prior.history
            history = beginReviewAction(original.name, leases: original.leases, targets: original.targets, recorder: original.recorder)
            prepareMetadataReviewAction(history, captures: captures)
            history.metadataCaptures.append(contentsOf: original.metadataCaptures.filter { !ids.contains($0.id) })
            history.previousLabels.merge(original.previousLabels) { _, before in before }
        } else {
            let name = captures.count == 1 ? "metadata edit" : "metadata edits on \(captures.count) photos"
            if review.template != nil {
                let batch = MetadataBatchJournal(root: batchUndoRoot, folder: review.lease.url, id: execution.jobID)
                let recorder = MetadataChangeRecorder(budget: reviewUndoHistory.budget, batch: batch)
                history = beginReviewAction(name, leases: [review.lease], targets: ids, recorder: recorder)
                prepareMetadataReviewAction(history, captures: captures)
            } else {
                history = beginMetadataReviewAction(name, captures: captures, lease: review.lease)
            }
        }
        let taskID = execution.jobID.uuidString
        batchTemplateExecutions.append(execution)
        startMetadataJobProgress(execution.jobID)
        let startMessage = if prior == nil {
            "Checking \(execution.total) selected frames before writing metadata."
        } else {
            "Rechecking \(execution.total) unwritten frames."
        }
        recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: prior == nil ? "Started" : "Retry started",
                     message: startMessage, affectedPath: execution.destination)
        if let warning = review.locationWarning {
            recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, severity: .warning,
                         step: "Template GPS", message: warning, affectedPath: execution.destination)
        }
        marksStore.beginWrites(ids)
        for id in ids { metadataSaves.advance(id) }
        metadataSaves.writes[taskID] = Task {
            defer {
                batchTemplateExecutions.removeAll { $0 === execution }
                stopMetadataJobProgress(execution.jobID)
                metadataSaves.writes.removeValue(forKey: taskID)
                metadataSaves.batchSidecarsReady.subtract(ids)
                marksStore.endWrites(ids)
                loadFocusedMetadata()
            }
            let outcomes = await performBatchTemplate(review, in: tab, execution: execution, recordingChanges: history.recorder)
            let result: BatchTemplateResult
            if let prior {
                let updates = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
                result = BatchTemplateResult(
                    jobID: execution.jobID, review: prior.review,
                    outcomes: prior.outcomes.map { updates[$0.id] ?? $0 }, history: history
                )
            } else {
                result = BatchTemplateResult(jobID: execution.jobID, review: review, outcomes: outcomes, history: history)
            }
            execution.result = result
            finishMetadataReviewAction(history, succeeded: result.isSuccessful)
            showBatchTemplateOutcome(result, destination: execution.destination)
        }
        return execution
    }

    private func performBatchTemplate(
        _ review: BatchTemplateReview, in tab: ReviewTab, execution: BatchTemplateExecution,
        recordingChanges: MetadataChangeRecorder
    ) async -> [BatchTemplateResult.Outcome] {
        let captures = review.targets.map(\.capture)
        var preflight: [String: BatchTemplateResult.Outcome] = [:]
        do {
            let changed = try await Self.batchChangedGroups(captures)
            for capture in captures where changed.contains(capture.id) {
                preflight[capture.id] = .init(capture, .conflict, "The photo or its companions changed.")
            }
        } catch {
            return captures.map { .init($0, .unwritten, error.localizedDescription) }
        }
        for (index, target) in review.targets.enumerated() {
            if preflight[target.capture.id] == nil {
                do {
                    try await metadata.validate(target.write)
                } catch {
                    preflight[target.capture.id] = batchFailure(for: target.capture, error: error, publicationPossible: false)
                }
            }
            if index.isMultiple(of: 16) || index == review.targets.count - 1 { execution.checked = index + 1 }
        }
        if !preflight.isEmpty {
            for target in review.targets {
                if recordingChanges.batch == nil, let issue = preflight[target.capture.id] {
                    logBatchTemplateIssue(issue, target: target, jobID: execution.jobID)
                }
            }
            return captures.map { preflight[$0.id] ?? .init($0, .unwritten) }
        }
        execution.isWriting = true
        recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: "Writing metadata",
                     message: "Checked all \(execution.total) frames in this attempt.", affectedPath: execution.destination)
        var effects = BatchTemplateMetadataEffects()
        var outcomes: [BatchTemplateResult.Outcome] = []
        outcomes.reserveCapacity(review.targets.count)
        for (index, target) in review.targets.enumerated() {
            guard !Task.isCancelled else { break }
            let capture = target.capture
            let outcome: BatchTemplateResult.Outcome
            do {
                let (write, pending) = try await commitCaptureMetadata(target.write, for: capture, in: tab, lease: review.lease,
                                                                       recordingChanges: recordingChanges)
                let result = write.snapshot
                marksStore.removeError(for: capture.id)
                await recordBatchTemplateMetadata(result, applying: target.authoredPatch ?? review.edit.patch,
                                                  to: write.imageOnlyCapture ?? capture, effects: &effects)
                if recordingChanges.batch == nil, focusedCapture?.id == capture.id { loadFocusedMetadata() }
                logUnsupportedMetadataTargets(for: capture, policy: review.policy, jobID: execution.jobID, workflow: .batchMetadata)
                let embedded: MetadataProjectionOutcome?
                if let pending {
                    let current = write.sidecarFile.map { capture.publishingSidecar($0, replacing: write.previousSidecar) } ?? capture
                    let imageWrite = enqueueMetadataEmbedding(pending, for: current, in: tab, lease: review.lease,
                                                              jobID: pending.id, workflow: .saveMetadata, priority: .batch,
                                                              recordingChanges: recordingChanges)
                    embedded = await metadataEmbeddingResult(imageWrite, for: current)
                } else {
                    embedded = nil
                }
                if let issue = embedded?.problem {
                    if recordingChanges.batch == nil, let pending { reportMetadataSaveIssue(issue, at: capture.sidecar, jobID: pending.id) }
                    outcome = .init(capture, .partial, issue)
                } else {
                    outcome = .init(capture, result.version == target.write.expectedVersion && !write.imageFilesChanged ? .unchanged : .saved)
                }
            } catch let failure as XMPSidecarWriteFailure {
                if recordingChanges.batch == nil { marksStore.setError(failure.localizedDescription, for: capture.id) }
                outcome = batchFailure(for: capture, error: failure.underlyingError,
                                       publicationPossible: failure.publication != .notPublished)
            } catch let failure as ImageOnlyMetadataWriteFailure {
                if recordingChanges.batch == nil { marksStore.setError(failure.localizedDescription, for: capture.id) }
                outcome = batchFailure(for: capture, error: failure, publicationPossible: failure.publicationPossible)
            } catch {
                if recordingChanges.batch == nil { marksStore.setError(error.localizedDescription, for: capture.id) }
                outcome = batchFailure(for: capture, error: error, publicationPossible: true)
            }
            outcomes.append(outcome)
            execution.processed = outcomes.count
            if outcome.status.needsAttention {
                if recordingChanges.batch == nil { logBatchTemplateIssue(outcome, target: target, jobID: execution.jobID) }
                break
            }
            execution.verified += 1
            if recordingChanges.batch == nil, (index + 1).isMultiple(of: 16) {
                finishBatchTemplateMetadata(effects, in: tab)
                effects = BatchTemplateMetadataEffects()
            }
        }
        outcomes.append(contentsOf: captures.dropFirst(outcomes.count).map { .init($0, .unwritten) })
        if let batch = recordingChanges.batch {
            var failure = outcomes.firstIndex { $0.status.needsAttention }
            var reason = failure.flatMap { outcomes[$0].detail } ?? "Metadata application was interrupted."
            if failure == nil {
                do { try await metadata.finishBatch(batch) }
                catch {
                    failure = 0
                    reason = error.localizedDescription
                }
            }
            if let failure {
                // Run compensation even if the submitting task was cancelled.
                let rollback = Task {
                    try await reverseTemplate(batch, captures: captures, original: recordingChanges.changes)
                }
                do { try await rollback.value }
                catch { reason += " Undo failed. \(error.localizedDescription)" }
                execution.verified = 0
                return captures.enumerated().map { index, capture in
                    index == failure ? .init(capture, .failed, reason) : .init(capture, .unwritten)
                }
            }
        }
        finishBatchTemplateMetadata(effects, in: tab)
        return outcomes
    }

    private func reverseTemplate(
        _ batch: MetadataBatchJournal, captures: [PhotoCapture], original: [MetadataFileChange] = []
    ) async throws {
        let restored = try await metadata.reverseBatch(batch)
        let previous = Dictionary(original.map { ($0.url, $0.before) }, uniquingKeysWith: { first, _ in first })
        var affected = [URL: Set<String>]()
        for capture in captures {
            affected[capture.sidecar, default: []].insert(capture.id)
            for file in capture.files { affected[file.url, default: []].insert(capture.id) }
        }
        var targets = Set<String>()
        for change in restored {
            if let old = previous[change.url] {
                reviewUndoHistory.rebind(old, to: change.before, at: change.url)
            }
            let ids = affected[change.url, default: []]
            publishUndoMetadata(change.before.file, replacing: change.after.file, at: change.url, targets: ids)
            targets.formUnion(ids)
        }
        try await reloadHistoryMetadata(targets)
    }

    func recoverInterruptedTemplates(in tab: ReviewTab, lease: FolderLease) async throws {
        for batch in try await metadata.pendingBatches(root: batchUndoRoot, folder: lease.url) {
            guard tab.lease === lease, !isQuitting else { return }
            guard !batchTemplateExecutions.contains(where: { $0.jobID == batch.id }) else { continue }
            try await reverseTemplate(batch, captures: tab.captures)
            if !jobOutcomes.contains(where: { $0.id == batch.id }) {
                showJobOutcome(JobStatus(id: batch.id, workflow: .batchMetadata, phase: .failed,
                                         destination: lease.url.path, message: "The interrupted template was undone."))
            }
        }
    }

    private func logBatchTemplateIssue(
        _ issue: BatchTemplateResult.Outcome, target: BatchTemplateReview.Target, jobID: UUID
    ) {
        recordJobLog(jobID: jobID, workflow: .batchMetadata, severity: .error, step: issue.status.rawValue,
                     message: batchTemplateIssueMessage(issue), affectedPath: target.write.sidecar.path)
    }

    private func showBatchTemplateOutcome(_ result: BatchTemplateResult, destination: String) {
        let saved = result.outcomes.count(where: { $0.status == .saved })
        let unchanged = result.outcomes.count(where: { $0.status == .unchanged })
        let attention = result.outcomes.count - saved - unchanged
        let summary = "\(saved) updated · \(unchanged) unchanged · \(attention) need attention"
        let issue = result.outcomes.first { $0.status.needsAttention && $0.status != .unwritten }
        let reason = issue.map(batchTemplateIssueMessage)
            ?? result.outcomes.first(where: { $0.status == .unwritten && $0.detail != nil })?.detail
        if attention > 0, result.review.template != nil {
            let problem = issue ?? result.outcomes.first { $0.detail != nil }
            let path = result.review.targets.first { $0.capture.id == problem?.id }?.write.sidecar.path
            showJobOutcome(JobStatus(id: result.jobID, workflow: .batchMetadata, phase: .failed,
                                     progress: .init(completed: 0, total: result.outcomes.count),
                                     destination: path ?? destination, message: reason ?? "Metadata application failed."))
            return
        }
        let message = reason.map { "\($0)\n\(summary)" } ?? summary
        showMetadataJobOutcome(JobStatus(id: result.jobID, workflow: .batchMetadata,
                                 phase: attention == 0 ? .done : .needsAttention,
                                 progress: .init(completed: saved + unchanged, total: result.outcomes.count),
                                 destination: destination, message: message))
    }

    private func batchTemplateIssueMessage(_ issue: BatchTemplateResult.Outcome) -> String {
        "\(issue.filename). \(issue.detail ?? issue.status.rawValue)"
    }

    private func batchScopeIssue(
        _ tab: ReviewTab, lease: FolderLease, surface: ReviewMode, selection: [String], captures: [PhotoCapture]
    ) -> BatchTemplateReviewError? {
        guard activeTab === tab, tab.lease === lease, tab.canReviewPhotos, tab.selectedIDs(in: surface) == Set(selection) else {
            return BatchTemplateReviewError("The folder or selection changed. Check the selection and try again.")
        }
        if metadataSaves.recovering.contains(tab.id) { return BatchTemplateReviewError(Self.metadataInspectionMessage) }
        guard !isQuitting, transferCommitTask == nil, tab.canWrite, !tab.isLoading else {
            return BatchTemplateReviewError("Wait for the folder and file operations to finish, then try again.")
        }
        for capture in captures {
            if tab.byID[capture.id] != capture {
                return BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
            }
            if metadataSaves.interruptedSidecars[capture.id] != nil {
                return BatchTemplateReviewError("\(capture.filename). \(InterruptedSidecarWrite.message)")
            }
            if let block = imageOnlyRecoveryBlock(for: capture) { return BatchTemplateReviewError(block) }
            if let block = transferBlock(for: capture) { return BatchTemplateReviewError("\(capture.filename). \(block)") }
            if capture.hasAmbiguousCompanions || draftStore.session(for: capture.id).draft?.isDirty == true || editorialPastes[capture.id] != nil
                || marksStore.entry(for: capture.id).isPending {
                return BatchTemplateReviewError("\(capture.filename) has unsaved edits, an ongoing write, or ambiguous companions.")
            }
        }
        return nil
    }

    @concurrent nonisolated private static func batchChangedGroups(_ captures: [PhotoCapture]) async throws -> Set<String> {
        try PhotoLibrary.changedCaptureGroups(captures)
    }

    private func batchFailure(
        for capture: PhotoCapture, error: any Error, publicationPossible: Bool
    ) -> BatchTemplateResult.Outcome {
        if publicationPossible { return .init(capture, .uncertain, error.localizedDescription) }
        let storeError = error as? XMPStoreError
        let status: BatchTemplateResult.Outcome.Status = storeError == .conflict || storeError == .sourceChanged ? .conflict : .failed
        return .init(capture, status, error.localizedDescription)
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
