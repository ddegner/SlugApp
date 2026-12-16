import AppKit
import Observation

/// Both review windows share one session's outcomes and acknowledgments.
@MainActor @Observable
final class ReviewActivityState {
    private(set) var outcomes: [JobStatus]
    private(set) var issues: [JobLogIssueGroup] = []
    private(set) var issueCount = 0

    @ObservationIgnored var failureSound: () -> Void = { NSSound.beep() }
    @ObservationIgnored private var announcedFailures = Set<UUID>()
    private let openedAt = Date()
    @ObservationIgnored private(set) var expirations: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var monitoring: Task<Void, Never>?
    @ObservationIgnored private var lastSummary = JobLogFooterSummary(occurrences: [], storageError: nil)
    @ObservationIgnored private var outcomeIssues: [UUID: JobLogEvent] = [:]
    @ObservationIgnored private var storageIssue: JobLogEvent?
    @ObservationIgnored private var tagIssue: JobLogEvent?
    @ObservationIgnored private var markIssue: JobLogEvent?
    @ObservationIgnored private var acknowledged = Set<UUID>()

    init(restored: [JobStatus] = []) {
        outcomes = restored.map(\.terminalOutcome)
        // A pending result restored from a receipt may predate this review session.
        for status in outcomes where status.phase == .failed || status.phase == .awaitingVerification || status.phase == .awaitingResult {
            outcomeIssues[status.id] = JobLogEvent(
                jobID: status.id, workflow: status.workflow, severity: status.phase == .failed ? .error : .warning, step: status.phase.title,
                message: status.message ?? status.headline, affectedPath: status.destination,
                timestamp: openedAt, id: status.id
            )
        }
        refreshIssues()
    }

    isolated deinit {
        monitoring?.cancel()
        for task in expirations.values { task.cancel() }
    }

    func monitor(_ jobLog: JobLog) {
        guard monitoring == nil else { return }
        monitoring = Task { [weak self, openedAt] in
            for await summary in jobLog.footerSummaries(since: openedAt) {
                guard !Task.isCancelled, let self else { return }
                apply(summary)
            }
        }
    }

    func apply(_ summary: JobLogFooterSummary) {
        if summary.storageError != lastSummary.storageError {
            storageIssue = summary.storageError.map {
                JobLogEvent(jobID: nil, workflow: .application, severity: .error, step: "Log Storage", message: $0)
            }
        }
        lastSummary = summary
        refreshIssues()
    }

    func show(_ status: JobStatus, event: JobLogEvent) {
        let id = status.id
        if event.severity == .error, status.workflow.usesWorkflowFeedback, announcedFailures.insert(id).inserted {
            failureSound()
        }
        expirations.removeValue(forKey: id)?.cancel()
        outcomes = [status] + outcomes.filter { $0.id != id }
        let issue = event.footerAttention == nil ? nil : event
        if issue != nil || outcomeIssues[id] != nil {
            outcomeIssues[id] = issue
            refreshIssues()
        }
        guard status.phase == .done else { return }
        expirations[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            expirations[id] = nil
            outcomes.removeAll { $0.id == id }
        }
    }

    func dismiss(_ id: UUID) {
        expirations.removeValue(forKey: id)?.cancel()
        if let index = outcomes.firstIndex(where: { $0.id == id }) { outcomes.remove(at: index) }
        if outcomeIssues.removeValue(forKey: id) != nil { refreshIssues() }
    }

    func setTagIssue(_ message: String?) {
        guard message != nil || tagIssue != nil else { return }
        tagIssue = message.map {
            JobLogEvent(jobID: nil, workflow: .application, severity: .error, step: "Save Tags", message: $0)
        }
        refreshIssues()
    }

    func setMarkNotice(_ id: UUID?) {
        guard id != nil || markIssue != nil else { return }
        markIssue = id.map {
            JobLogEvent(jobID: nil, workflow: .application, severity: .warning, step: "Mark Skipped",
                        message: "Wait for the photo, then try again.", id: $0)
        }
        refreshIssues()
    }

    func acknowledge(_ groups: [JobLogIssueGroup]) {
        acknowledged.formUnion(groups.flatMap(\.occurrenceIDs))
        refreshIssues()
    }

    private func refreshIssues() {
        // Show a pending issue immediately, then use its logged occurrence once it arrives.
        var occurrences = lastSummary.occurrences
        if !outcomeIssues.isEmpty {
            let loggedJobs = Set(occurrences.compactMap(\.jobID))
            for status in outcomes where !loggedJobs.contains(status.id) {
                if let issue = outcomeIssues[status.id] { occurrences.append(issue) }
            }
        }
        occurrences += [storageIssue, tagIssue, markIssue].compactMap { $0 }
        let groups = JobLogSnapshot.groupIssues(occurrences, excluding: acknowledged)
        issues = groups
        // Keep the closed footer icon independent of changes to the details of an issue.
        issueCount = groups.count
    }
}
