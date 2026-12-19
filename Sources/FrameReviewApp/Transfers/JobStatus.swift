import Foundation
import FrameReviewCore
import Observation

extension JobLogWorkflow {
    init(_ summary: FileJobSummary) {
        if summary.kind == .rename { self = .rename }
        else if summary.isPhotoCopy { self = .copyPhotos }
        else if summary.autoIngestRuleID != nil { self = .autoIngest }
        else { self = .ingest }
    }

    var runningTitle: String {
        switch self {
        case .ingest, .autoIngest: "Ingesting"
        case .copyPhotos: "Copying photos"
        case .rename: "Renaming"
        case .export: "Exporting"
        case .captureOneCatalog: "Creating Capture One catalog"
        case .saveMetadata: "Saving metadata"
        case .batchMetadata: "Applying metadata"
        case .embedMetadata: "Embedding metadata"
        default: rawValue
        }
    }
}

struct JobStatus: Equatable, Identifiable {
    enum Phase: Equatable {
        case preparing, checking, running, stopping, done, stopped, failed, awaitingResult, awaitingVerification, needsAttention

        var title: String {
            switch self {
            case .preparing: "Preparing"
            case .checking: "Checking"
            case .running: "Running"
            case .stopping: "Stop requested"
            case .done: "Done"
            case .stopped: "Stopped"
            case .failed: "Failed"
            case .awaitingResult: "Awaiting export result"
            case .awaitingVerification: "Awaiting verification"
            case .needsAttention: "Needs attention"
            }
        }

        var active: Bool {
            switch self {
            case .preparing, .checking, .running, .stopping: true
            case .done, .stopped, .failed, .awaitingResult, .awaitingVerification, .needsAttention: false
            }
        }

        var showsError: Bool { self == .failed || self == .needsAttention }
    }

    typealias Count = JobProgressCount

    let id: UUID
    let workflow: JobLogWorkflow
    var phase: Phase
    var progress: Count?
    var primary: Count?
    var backup: Count?
    var destination: String?
    var backupDestination: String?
    var message: String?
    var failedCount: Int?
    var canStop = false
    var isQueued = false
    var titleOverride: String?
    // The provider receipt stays available for duplicate prevention and read-only verification.
    var terminalOutcome: JobStatus {
        guard workflow == .export || workflow == .captureOneCatalog,
              [.awaitingResult, .awaitingVerification, .needsAttention].contains(phase) else { return self }
        var result = self
        result.phase = .failed
        return result
    }

    var showsProgressImmediately: Bool {
        [.ingest, .saveMetadata, .batchMetadata, .embedMetadata].contains(workflow)
    }

    var headline: String {
        if let titleOverride { return titleOverride }
        if phase == .running { return workflow.runningTitle }
        if phase == .awaitingResult { return phase.title }
        return "\(workflow.rawValue) · \(phase.title)"
    }

    var actionName: String { workflow == .application ? titleOverride ?? workflow.rawValue : workflow.rawValue }

    var stopLabel: String { "Stop " + actionName }

    var progressLabel: String? {
        guard let progress else { return nil }
        let singular = progress.total == 1
        let units = switch workflow {
        case .export: singular ? "photo prepared" : "photos prepared"
        case .ingest where phase == .preparing: singular ? "capture checked" : "captures checked"
        case .batchMetadata:
            "\(singular ? "photo" : "photos") \(phase == .checking ? "checked" : "verified")"
        default: singular ? "file verified" : "files verified"
        }
        return "\(progress.completed) of \(progress.total) \(units)"
    }

    static func transfer(_ summary: FileJobSummary, progress: LiveTransferProgress?, phase: Phase, message: String? = nil,
                         destinations: CopyDestinations? = nil) -> Self {
        let matching = progress.flatMap { $0.jobID == summary.id ? $0 : nil }
        let live = phase.active ? matching : nil
        let confirmed = matching.flatMap { value in
            value.completedCount == summary.completedCount && value.totalCount == summary.totalCount ? value : nil
        }
        let reported = live ?? confirmed
        let primary = (destinations?.primary ?? reported?.primary).flatMap {
            $0.total > 0 ? Count(completed: $0.completed, total: $0.total) : nil
        }
        let backup = (destinations?.backup ?? reported?.backup).flatMap {
            $0.total > 0 ? Count(completed: $0.completed, total: $0.total) : nil
        }
        let count = Count(completed: live?.completedCount ?? summary.completedCount, total: live?.totalCount ?? summary.totalCount)
        let workflow = JobLogWorkflow(summary)
        return JobStatus(
            id: summary.id, workflow: workflow, phase: phase, progress: count,
            primary: primary, backup: backup,
            destination: summary.primaryDirectory?.path, backupDestination: summary.backupDirectory?.path,
            message: message, failedCount: live?.failedCount ?? summary.failedCount,
            canStop: phase == .running && [.ingest, .autoIngest, .copyPhotos, .rename].contains(workflow)
        )
    }

    static func exportOutcome(_ record: ExportJobRecord) -> Self {
        var phase: Phase
        if record.hasConfirmedDelivery {
            phase = .done
        } else if record.refusedBeforeLaunch == true {
            phase = .failed
        } else if record.stoppedBeforeLaunch || record.interruptedOnQuit == true {
            phase = .stopped
        } else if record.failed > 0 || record.message != nil {
            phase = .failed
        } else if record.cooperativeStopRequested == true, record.runnerReturned {
            phase = .stopped
        } else {
            phase = record.runnerReturned ? .failed : .awaitingResult
        }
        let unattempted = record.stoppedBeforeLaunch ? record.pending : 0
        let count = "\(record.accepted) exported · \(record.failed) failed · \(record.pending - unattempted) uncertain · \(unattempted) unattempted"
        let message = record.deliveryUnknown
            ? ["The exporter did not confirm the complete job.", count, record.message].compactMap { $0 }.joined(separator: " ")
            : record.message ?? count
        return JobStatus(id: record.id, workflow: .export, phase: phase,
                         destination: record.manifest.destination, message: message)
    }
}

@MainActor @Observable
final class ReviewJobActivityClock {
    private(set) var visibleIDs = Set<UUID>()
    @ObservationIgnored private var deadlines: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored private var observation: ObservationTracking.Token?

    func observe(_ active: @escaping @MainActor () -> [JobStatus]) {
        // Publish immediately. The initial observation callback runs on the next actor turn.
        update(active: active())
        observation = withContinuousObservation(options: .didSet) { [weak self] _ in
            self?.update(active: active())
        }
    }

    func update(active: [JobStatus], now: ContinuousClock.Instant = .now) {
        let ids = Set(active.map(\.id))
        let previous = deadlines
        deadlines = deadlines.filter { ids.contains($0.key) }
        for status in active where deadlines[status.id] == nil {
            deadlines[status.id] = now.advanced(by: status.showsProgressImmediately ? .zero : .milliseconds(500))
        }
        let ready = Set(deadlines.compactMap { $0.value <= now ? $0.key : nil })
        // Observation compares the sets on assignment. Avoid tracking our own output.
        visibleIDs = ready
        guard previous != deadlines || wake == nil else { return }
        wake?.cancel()
        wake = nil
        scheduleNext(after: now)
    }

    private func scheduleNext(after now: ContinuousClock.Instant) {
        guard let next = deadlines.values.filter({ $0 > now }).min() else { return }
        wake = Task { [weak self] in
            do { try await Task.sleep(until: next, clock: .continuous) }
            catch { return }
            guard let self else { return }
            wake = nil
            let current = ContinuousClock.now
            visibleIDs = Set(deadlines.compactMap { $0.value <= current ? $0.key : nil })
            scheduleNext(after: current)
        }
    }
}

extension Workspace {
    var displayedJobStatus: JobStatus? { displayedJobStatuses.first }

    var displayedJobStatuses: [JobStatus] { jobStatuses(includingBriefMetadataJobs: false) }

    func jobStatuses(includingBriefMetadataJobs: Bool) -> [JobStatus] {
        let active = activeJobStatuses(includingBriefMetadataJobs: includingBriefMetadataJobs)
        let activeIDs = Set(active.map(\.id))
        return active + jobOutcomes.filter { !activeIDs.contains($0.id) }
    }

    var footerProgress: JobStatus? {
        let active = activeJobStatuses().filter {
            $0.phase.active && ($0.showsProgressImmediately || jobActivityClock.visibleIDs.contains($0.id))
        }
        return active.first { $0.workflow == .ingest } ?? active.first
    }

    func monitorJobActivity() {
        jobActivityClock.observe { [weak self] in self?.activeJobStatuses() ?? [] }
    }

    private func activeJobStatuses(includingBriefMetadataJobs: Bool = false) -> [JobStatus] {
        var statuses: [JobStatus] = []
        if let tab = activeTab, let title = tab.isLoading ? "Reading folder" :
            tab.metadataLoading ? "Reading ratings and labels" : tab.customSortPending ? "Sorting photos" : nil {
            statuses.append(JobStatus(id: tab.id, workflow: .application, phase: .running, titleOverride: title))
        }
        statuses += readingFolderListings.map {
            JobStatus(id: $0.key, workflow: .application, phase: .running,
                      destination: $0.value, titleOverride: "Reading subfolders")
        }
        if let printJobStatus { statuses.append(printJobStatus) }
        if var status = dropJobStatus {
            status.canStop = dropTransferTask != nil && status.phase != .stopping
            statuses.append(status)
        }
        if var status = reviewUndoProgress, includingBriefMetadataJobs || visibleMetadataJobs.contains(status.id) {
            status.canStop = reviewUndoTask != nil && status.phase != .stopping
            statuses.append(status)
        }
        if runningTransfer, let summary = currentJobSummary {
            statuses.append(.transfer(summary, progress: liveTransferProgress, phase: transferStopRequested ? .stopping : .running))
        } else if let draft = ingestDraft, draft.isStartingIngest {
            statuses.append(JobStatus(id: draft.id, workflow: .ingest, phase: .preparing,
                                      progress: draft.committing ? nil : draft.ingestPreparationProgress,
                                      destination: draft.primary?.url.path,
                                      titleOverride: draft.committing ? "Starting copy…" : "Preparing ingest…"))
        }
        if let activity = exports.activity {
            switch activity {
            case let .preparing(id, completed, total):
                statuses.append(JobStatus(id: id, workflow: .export, phase: .preparing,
                                          progress: .init(completed: completed, total: total),
                                          destination: exports.draft?.destination, canStop: true))
            case let .sending(id, stopRequested):
                statuses.append(JobStatus(id: id, workflow: .export, phase: stopRequested ? .stopping : .running,
                                          destination: exports.records.first { $0.id == id }?.manifest.destination,
                                          message: exports.jobError(for: id), canStop: !stopRequested))
            }
        }
        if let catalog = captureOneCatalogStatus { statuses.append(catalog) }
        if let embedding = metadataEmbeddingProgress, includingBriefMetadataJobs || visibleMetadataJobs.contains(embedding.jobID) {
            statuses.append(embedding.jobStatus)
        }
        statuses.append(contentsOf: batchTemplateExecutions.reversed()
            .filter { includingBriefMetadataJobs || visibleMetadataJobs.contains($0.jobID) }.map(\.jobStatus))
        if includingBriefMetadataJobs {
            for (id, description) in metadataSaves.queuedEdits {
                statuses.append(JobStatus(id: id, workflow: .saveMetadata, phase: .preparing,
                                          message: description, isQueued: true))
            }
            let ids = metadataSaves.pendingReviewPhotoIDs(marks: marksStore, drafts: draftStore)
            if reviewMetadataActivity != nil || (!ids.isEmpty && metadataSaves.queuedEdits.isEmpty) {
                let message: String?
                if ids.count == 1, let id = ids.first {
                    message = tabs.lazy.compactMap { $0.byID[id]?.filename }.first ?? "1 photo pending"
                } else {
                    message = ids.isEmpty ? nil : "\(ids.count) photos pending"
                }
                statuses.append(JobStatus(id: reviewMetadataActivity ?? metadataSaves.queuedActivityID,
                                          workflow: .saveMetadata, phase: .running, message: message))
            }
        } else if let id = reviewMetadataActivity, visibleMetadataJobs.contains(id) {
            statuses.append(JobStatus(id: id, workflow: .saveMetadata, phase: .running))
        }
        return statuses
    }

    func startMetadataJobProgress(_ id: UUID) {
        guard !visibleMetadataJobs.contains(id), metadataJobRevealTasks[id] == nil else { return }
        let delay = metadataProgressDelay
        metadataJobRevealTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.metadataJobRevealTasks.removeValue(forKey: id)
            self.visibleMetadataJobs.insert(id)
        }
    }

    func stopMetadataJobProgress(_ id: UUID) {
        metadataJobRevealTasks.removeValue(forKey: id)?.cancel()
        visibleMetadataJobs.remove(id)
    }

    func beginReviewMetadataWrite() {
        reviewMetadataWriteCount += 1
        guard reviewMetadataActivity == nil else { return }
        let id = UUID()
        reviewMetadataActivity = id
        startMetadataJobProgress(id)
    }

    func endReviewMetadataWrite() {
        reviewMetadataWriteCount -= 1
        guard reviewMetadataWriteCount == 0, let id = reviewMetadataActivity else { return }
        stopMetadataJobProgress(id)
        reviewMetadataActivity = nil
    }

    @discardableResult
    func showJobOutcome(_ status: JobStatus, context: JobLogEvent.Context = .init(), logStep: String? = nil) -> JobLogEvent {
        let status = status.terminalOutcome
        let severity: JobLogSeverity = switch status.phase {
        case .failed, .needsAttention: .error
        case .stopped, .awaitingResult, .awaitingVerification: .warning
        default: .info
        }
        let awaitingResult = status.phase == .awaitingResult || status.phase == .awaitingVerification
        var context = context
        context.action = context.action ?? status.titleOverride
        if let primary = status.primary {
            context.transfer = .init(primary: primary, backup: status.backup, backupPath: status.backupDestination)
        }
        let event = recordJobLog(jobID: status.id, workflow: status.workflow, severity: severity,
                                 step: logStep ?? status.phase.title, message: status.message ?? status.progressLabel ?? status.headline,
                                 affectedPath: status.destination, attention: awaitingResult ? .untilJobCompletes : nil,
                                 context: context == .init() ? nil : context)
        if status.phase == .done, [.saveMetadata, .batchMetadata, .embedMetadata].contains(status.workflow) {
            // The edited value is the confirmation. Keep the verification receipt in the Log.
            dismissJobOutcome(status.id)
        } else {
            reviewActivity.show(status, event: event)
        }
        return event
    }

    func dismissJobOutcome(_ id: UUID) {
        reviewActivity.dismiss(id)
        if currentJobSummary?.id == id { operationMessage = nil }
    }

    func stopJob(_ status: JobStatus) {
        guard let current = activeJobStatuses(includingBriefMetadataJobs: true).first(where: { $0.id == status.id }), current.canStop else { return }
        switch current.workflow {
        case .export:
            Task { await exports.stop(jobID: current.id) }
        case .application:
            if current.id == dropJobStatus?.id {
                dropJobStatus?.phase = .stopping
                cancelPhotoTransferConflict()
                dropTransferTask?.cancel()
            } else if current.id == reviewUndoProgress?.id {
                reviewUndoProgress?.phase = .stopping
                reviewUndoTask?.cancel()
            }
        case .printPhotos:
            printJobStatus?.phase = .stopping
            printJobStatus?.canStop = false
            printTask?.cancel()
        case .batchMetadata:
            batchTemplateExecutions.first { $0.jobID == current.id }?.stopRequested = true
        case .embedMetadata:
            stopMetadataEmbedding(jobID: status.id)
        case .ingest, .autoIngest, .copyPhotos, .rename:
            stopTransfer()
        default:
            break
        }
    }
}
