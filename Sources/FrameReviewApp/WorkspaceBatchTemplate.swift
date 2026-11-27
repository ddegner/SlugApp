import Foundation
import FrameReviewCore
import Observation

enum BatchMetadataEdit {
    case template(CaptionTemplate, XMPPatch)
    case fields(XMPPatch)
    case editorialPaste(EditorialMetadataSnapshot)

    var template: CaptionTemplate? {
        if case let .template(template, _) = self { return template }
        return nil
    }

    var patch: XMPPatch {
        switch self {
        case .template(_, let patch), .fields(let patch): patch
        case .editorialPaste: XMPPatch()
        }
    }

    var hasChanges: Bool {
        if case .editorialPaste = self { return true }
        return patch != XMPPatch()
    }
}

struct BatchTemplateReview {
    struct Target {
        let capture: PhotoCapture
        let write: XMPSidecarWritePlan
    }

    let tabID: UUID
    let lease: FolderLease
    let selection: [String]
    let edit: BatchMetadataEdit
    let timeZone: TimeZone
    let locale: Locale
    let calendar: Calendar
    let targets: [Target]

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

    var isSuccessful: Bool { !outcomes.contains { $0.status.needsAttention } }

    var retryableIDs: Set<String> {
        Set(outcomes.lazy.filter { $0.status.mayReviewAgain }.map(\.id))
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
                  progress: isWriting ? .init(completed: previousVerified + verified, total: scopeTotal)
                      : .init(completed: checked, total: total),
                  destination: destination,
                  message: isWriting ? "Writing and verifying XMP sidecars." : "Checking the selected frames and sidecars.")
    }
}

struct BatchTemplateReviewError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension Workspace {
    func startBatchTemplate(
        _ template: CaptionTemplate, retrying prior: BatchTemplateResult? = nil
    ) async throws -> BatchTemplateExecution {
        let review = try await prepareBatchTemplate(template, retrying: prior)
        try Task.checkCancellation()
        return try applyBatchTemplate(review, merging: prior)
    }

    func prepareBatchTemplate(
        _ template: CaptionTemplate, retrying prior: BatchTemplateResult? = nil
    ) async throws -> BatchTemplateReview {
        if prior == nil, let error = template.validationError { throw error }
        let timeZone = TimeZone.current
        let edit = BatchMetadataEdit.template(template, template.xmpPatch.resolvingToday(in: timeZone))
        return try await prepareBatchMetadata(edit, in: timeZone, retrying: prior)
    }

    func startSelectionMetadataBatch(
        _ edit: BatchMetadataEdit, scope: SelectionMetadataScope,
        baseline: [String: SelectionMetadataBaseline.Target], retrying prior: BatchTemplateResult?
    ) async throws -> BatchTemplateExecution {
        guard selectionMetadataScope == scope else {
            throw BatchTemplateReviewError("The visible selection changed. Return to the original selection to save these edits.")
        }
        let review = try await prepareBatchMetadata(edit, in: .current, baseline: baseline, retrying: prior)
        try Task.checkCancellation()
        guard selectionMetadataScope == scope else {
            throw BatchTemplateReviewError("The visible selection changed. Return to the original selection to save these edits.")
        }
        return try applyBatchTemplate(review, merging: prior)
    }

    private func prepareBatchMetadata(
        _ proposedEdit: BatchMetadataEdit, in proposedTimeZone: TimeZone,
        baseline: [String: SelectionMetadataBaseline.Target]? = nil,
        retrying prior: BatchTemplateResult?
    ) async throws -> BatchTemplateReview {
        guard let tab = activeTab else { throw BatchTemplateReviewError("Open the folder with the selected frames.") }
        let lease = tab.lease
        let selected = currentSelection
        let selection = selected.map(\.id)
        let captures: [PhotoCapture]
        let timeZone: TimeZone
        let locale: Locale
        let calendar: Calendar
        let edit: BatchMetadataEdit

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
        } else {
            captures = selected
            timeZone = proposedTimeZone
            locale = .current
            calendar = .current
            edit = proposedEdit
        }

        guard !captures.isEmpty, edit.hasChanges else {
            throw BatchTemplateReviewError("Select frames and enable the fields to apply.")
        }
        if let error = batchScopeIssue(tab, lease: lease, selection: selection, captures: captures) { throw error }
        let changed = try await batchChangedGroups(captures)
        if let capture = captures.first(where: { changed.contains($0.id) }) {
            throw BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
        }
        let planner = XMPStore(qos: .utility)
        var targets: [BatchTemplateReview.Target] = []
        targets.reserveCapacity(captures.count)
        for capture in captures {
            try Task.checkCancellation()
            do {
                let expected = baseline?[capture.id]
                if baseline != nil, expected?.capture != capture { throw XMPStoreError.sourceChanged }
                let write: XMPSidecarWritePlan
                switch edit {
                case .editorialPaste(let snapshot):
                    write = try await planner.planEditorialMetadataPaste(
                        snapshot, to: capture, expectedSidecarVersion: expected?.version
                    )
                case .template, .fields:
                    write = try await planner.planSidecarWrite(
                        edit.patch, to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind != .xmp },
                        inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: timeZone,
                        locale: locale, calendar: calendar,
                        requiresExistingSidecar: capture.files.contains { $0.kind == .xmp },
                        validatingCapture: capture, prepareReplacement: baseline != nil,
                        expectedSidecarVersion: expected?.version
                    )
                }
                targets.append(.init(capture: capture, write: write))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        if let error = batchScopeIssue(tab, lease: lease, selection: selection, captures: captures) { throw error }
        return BatchTemplateReview(tabID: tab.id, lease: lease, selection: selection, edit: edit,
                                   timeZone: timeZone, locale: locale, calendar: calendar, targets: targets)
    }

    func applyBatchTemplate(
        _ review: BatchTemplateReview, merging prior: BatchTemplateResult? = nil
    ) throws -> BatchTemplateExecution {
        guard let tab = activeTab, tab.id == review.tabID else {
            throw BatchTemplateReviewError("The folder changed. Check the selection and try again.")
        }
        let captures = review.targets.map(\.capture)
        if let error = batchScopeIssue(tab, lease: review.lease, selection: review.selection, captures: captures) { throw error }
        let ids = Set(captures.map(\.id))
        if let prior, (ids != prior.retryableIDs || review.tabID != prior.review.tabID || review.lease !== prior.review.lease) {
            throw BatchTemplateReviewError("The retry must include only the unwritten files.")
        }
        let execution = BatchTemplateExecution(review: review, prior: prior)
        let taskID = execution.jobID.uuidString
        batchTemplateExecutions.append(execution)
        let startMessage = if prior == nil {
            "Checking \(execution.total) selected frames before writing XMP sidecars."
        } else {
            "Rechecking \(execution.total) unwritten frames."
        }
        recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: prior == nil ? "Started" : "Retry started",
                     message: startMessage, affectedPath: execution.destination)
        metadataPending.formUnion(ids)
        for id in ids { metadataWriteGeneration[id, default: 0] += 1 }
        focusedMetadataWrites[taskID] = Task {
            defer {
                batchTemplateExecutions.removeAll { $0 === execution }
                focusedMetadataWrites.removeValue(forKey: taskID)
                metadataPending.subtract(ids)
                loadFocusedMetadata()
            }
            let outcomes = await performBatchTemplate(review, in: tab, execution: execution)
            let result: BatchTemplateResult
            if let prior {
                let updates = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
                result = BatchTemplateResult(
                    jobID: execution.jobID, review: prior.review, outcomes: prior.outcomes.map { updates[$0.id] ?? $0 }
                )
            } else {
                result = BatchTemplateResult(jobID: execution.jobID, review: review, outcomes: outcomes)
            }
            execution.result = result
            showBatchTemplateOutcome(result, destination: execution.destination)
        }
        return execution
    }

    private func performBatchTemplate(
        _ review: BatchTemplateReview, in tab: ReviewTab, execution: BatchTemplateExecution
    ) async -> [BatchTemplateResult.Outcome] {
        let captures = review.targets.map(\.capture)
        var preflight: [String: BatchTemplateResult.Outcome] = [:]
        do {
            let changed = try await batchChangedGroups(captures)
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
                if let issue = preflight[target.capture.id] {
                    logBatchTemplateIssue(issue, target: target, jobID: execution.jobID)
                }
            }
            return captures.map { preflight[$0.id] ?? .init($0, .unwritten) }
        }
        if let error = batchScopeIssue(tab, lease: review.lease, selection: review.selection,
                                       captures: captures, reserved: true, accepted: true) {
            return captures.map { .init($0, .unwritten, error.localizedDescription) }
        }

        execution.isWriting = true
        recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, step: "Writing sidecars",
                     message: "Checked all \(execution.total) frames in this attempt.", affectedPath: execution.destination)
        var effects = BatchTemplateMetadataEffects()
        var outcomes: [BatchTemplateResult.Outcome] = []
        outcomes.reserveCapacity(review.targets.count)
        var verified = 0
        for (index, target) in review.targets.enumerated() {
            let capture = target.capture
            let outcome: BatchTemplateResult.Outcome
            do {
                let result = try await metadata.apply(target.write)
                await recordBatchTemplateMetadata(result, applying: review.edit.patch, to: capture, effects: &effects)
                let status: BatchTemplateResult.Outcome.Status = result.version == target.write.expectedVersion ? .unchanged : .saved
                outcome = .init(capture, status)
                verified += 1
            } catch let failure as XMPSidecarWriteFailure {
                metadataErrors[capture.id] = failure.localizedDescription
                outcome = batchFailure(for: capture, error: failure.underlyingError,
                                       publicationPossible: failure.publication != .notPublished)
            } catch {
                metadataErrors[capture.id] = error.localizedDescription
                outcome = batchFailure(for: capture, error: error, publicationPossible: true)
            }
            outcomes.append(outcome)
            if outcome.status.needsAttention { logBatchTemplateIssue(outcome, target: target, jobID: execution.jobID) }
            if index.isMultiple(of: 16) || index == review.targets.count - 1 {
                execution.processed = index + 1
                execution.verified = verified
            }
        }
        finishBatchTemplateMetadata(effects, in: tab)
        return outcomes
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
        let message = reason.map { "\($0)\n\(summary)" } ?? summary
        showJobOutcome(JobStatus(id: result.jobID, workflow: .batchMetadata,
                                 phase: attention == 0 ? .done : .needsAttention,
                                 progress: .init(completed: saved + unchanged, total: result.outcomes.count),
                                 destination: destination, message: message))
    }

    private func batchTemplateIssueMessage(_ issue: BatchTemplateResult.Outcome) -> String {
        "\(issue.filename). \(issue.detail ?? issue.status.rawValue)"
    }

    private func batchScopeIssue(
        _ tab: ReviewTab, lease: FolderLease, selection: [String], captures: [PhotoCapture],
        reserved: Bool = false, accepted: Bool = false
    ) -> BatchTemplateReviewError? {
        guard activeTab === tab, tab.lease === lease, tab.canReviewPhotos, tab.visibleSelectionIDs == Set(selection) else {
            return BatchTemplateReviewError("The folder or selection changed. Check the selection and try again.")
        }
        guard (accepted || !isQuitting), transferCommitTask == nil, tab.canWrite, !tab.isLoading else {
            return BatchTemplateReviewError("Wait for the folder and file operations to finish, then try again.")
        }
        for capture in captures {
            if tab.byID[capture.id] != capture {
                return BatchTemplateReviewError("\(capture.filename) changed. Refresh the folder and try again.")
            }
            if let block = transferBlock(for: capture) { return BatchTemplateReviewError("\(capture.filename). \(block)") }
            if capture.hasAmbiguousCompanions || drafts[capture.id]?.isDirty == true || editorialPastes[capture.id] != nil
                || (!reserved && metadataPending.contains(capture.id)) {
                return BatchTemplateReviewError("\(capture.filename) has unsaved edits, an ongoing write, or ambiguous companions.")
            }
        }
        return nil
    }

    private func batchChangedGroups(_ captures: [PhotoCapture]) async throws -> Set<String> {
        let task = Task.detached(priority: .utility) { try PhotoLibrary.changedCaptureGroups(captures) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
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
}

struct WrittenReviewLabel {
    let value: String?
    let isExplicit: Bool
}
