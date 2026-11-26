import Foundation
import FrameReviewCore
import Observation

struct BatchTemplateReview {
    struct Target {
        let capture: PhotoCapture
        let write: XMPSidecarWritePlan
    }

    let tabID: UUID
    let lease: FolderLease
    let selection: [String]
    let template: CaptionTemplate
    let patch: XMPPatch
    let timeZone: TimeZone
    let locale: Locale
    let calendar: Calendar
    let targets: [Target]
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

    let review: BatchTemplateReview
    let outcomes: [Outcome]

    var isSuccessful: Bool { !outcomes.contains { $0.status.needsAttention } }

    var retryableIDs: Set<String> {
        Set(outcomes.lazy.filter { $0.status.mayReviewAgain }.map(\.id))
    }
}

@MainActor @Observable
final class BatchTemplateExecution {
    let total: Int
    var checked = 0
    var processed = 0
    var result: BatchTemplateResult?

    init(total: Int) { self.total = total }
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
        guard let tab = activeTab else { throw BatchTemplateReviewError("Open the folder with the selected frames.") }
        let lease = tab.lease
        let selected = currentSelection
        let selection = selected.map(\.id)
        let captures: [PhotoCapture]
        let timeZone: TimeZone
        let locale: Locale
        let calendar: Calendar
        let patch: XMPPatch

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
            patch = prior.review.patch
        } else {
            if let error = template.validationError { throw error }
            captures = selected
            timeZone = .current
            locale = .current
            calendar = .current
            patch = template.xmpPatch.resolvingToday(in: timeZone)
        }

        guard !captures.isEmpty, patch != XMPPatch() else {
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
                let write = try await planner.planSidecarWrite(
                    patch, to: capture.sidecar, sourceFiles: capture.files.filter { $0.kind != .xmp },
                    inheritingKeywordsFrom: capture.primary, fixedDateTimeZone: timeZone,
                    locale: locale, calendar: calendar,
                    requiresExistingSidecar: capture.files.contains { $0.kind == .xmp },
                    validatingCapture: capture
                )
                targets.append(.init(capture: capture, write: write))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw BatchTemplateReviewError("\(capture.filename). \(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        if let error = batchScopeIssue(tab, lease: lease, selection: selection, captures: captures) { throw error }
        return BatchTemplateReview(tabID: tab.id, lease: lease, selection: selection, template: template,
                                   patch: patch, timeZone: timeZone, locale: locale, calendar: calendar, targets: targets)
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
        let taskID = UUID().uuidString
        let execution = BatchTemplateExecution(total: captures.count)
        metadataPending.formUnion(ids)
        for id in ids { metadataWriteGeneration[id, default: 0] += 1 }
        focusedMetadataWrites[taskID] = Task {
            defer {
                focusedMetadataWrites.removeValue(forKey: taskID)
                metadataPending.subtract(ids)
                loadFocusedMetadata()
            }
            let outcomes = await performBatchTemplate(review, in: tab, execution: execution)
            if let prior {
                let updates = Dictionary(uniqueKeysWithValues: outcomes.map { ($0.id, $0) })
                execution.result = BatchTemplateResult(
                    review: prior.review, outcomes: prior.outcomes.map { updates[$0.id] ?? $0 }
                )
            } else {
                execution.result = BatchTemplateResult(review: review, outcomes: outcomes)
            }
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
            return captures.map { preflight[$0.id] ?? .init($0, .unwritten) }
        }
        if let error = batchScopeIssue(tab, lease: review.lease, selection: review.selection,
                                       captures: captures, reserved: true, accepted: true) {
            return captures.map { .init($0, .unwritten, error.localizedDescription) }
        }

        var effects = BatchTemplateMetadataEffects()
        var outcomes: [BatchTemplateResult.Outcome] = []
        outcomes.reserveCapacity(review.targets.count)
        for (index, target) in review.targets.enumerated() {
            let capture = target.capture
            do {
                let result = try await metadata.apply(target.write)
                recordBatchTemplateMetadata(result, for: capture, effects: &effects)
                let status: BatchTemplateResult.Outcome.Status = result.version == target.write.expectedVersion ? .unchanged : .saved
                outcomes.append(.init(capture, status))
            } catch let failure as XMPSidecarWriteFailure {
                metadataErrors[capture.id] = failure.localizedDescription
                outcomes.append(batchFailure(for: capture, error: failure.underlyingError,
                                             publicationPossible: failure.publication != .notPublished))
            } catch {
                metadataErrors[capture.id] = error.localizedDescription
                outcomes.append(batchFailure(for: capture, error: error, publicationPossible: true))
            }
            if index.isMultiple(of: 16) || index == review.targets.count - 1 { execution.processed = index + 1 }
        }
        finishBatchTemplateMetadata(effects, in: tab)
        return outcomes
    }

    private func batchScopeIssue(
        _ tab: ReviewTab, lease: FolderLease, selection: [String], captures: [PhotoCapture],
        reserved: Bool = false, accepted: Bool = false
    ) -> BatchTemplateReviewError? {
        guard activeTab === tab, tab.lease === lease, currentSelection.map(\.id) == selection else {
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
            if capture.hasAmbiguousCompanions || drafts[capture.id]?.isDirty == true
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
    var labels: [String: String] = [:]
}
