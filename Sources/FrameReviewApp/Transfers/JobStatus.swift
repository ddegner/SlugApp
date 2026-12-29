import Foundation
import FrameReviewCore
import Observation

extension OperationOutcome {
    var deliveryStep: String {
        switch self {
        case .verified: "Accepted"
        case .failed: "Failed"
        case .uncertain: "Unconfirmed"
        case .unattempted: "Unsent"
        }
    }
}

/// Each requested destination contributes exactly once, including those with no receipt.
struct DeliveryCounts {
    let total: Int
    private(set) var accepted = 0
    private(set) var failed = 0
    private(set) var unconfirmed = 0
    var unsent: Int { total - accepted - failed - unconfirmed }
    var summary: String {
        "\(accepted) accepted · \(failed) failed · \(unconfirmed) unconfirmed · \(unsent) unsent"
    }

    mutating func include(_ outcome: OperationOutcome) {
        switch outcome {
        case .verified: accepted += 1
        case .failed: failed += 1
        case .uncertain: unconfirmed += 1
        case .unattempted: break
        }
    }
}

extension JobLogWorkflow {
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
            case .awaitingVerification: "Awaiting confirmation"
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
    var failedCount = 0
    var destination: String?
    var backupDestination: String?
    var message: String?
    var canStop = false
    var isQueued = false
    var titleOverride: String?
    /// A recoverable command can identify the same report across launches.
    var reportID: UUID?
    // The provider receipt stays available for duplicate prevention and read-only verification.
    var terminalOutcome: JobStatus {
        guard workflow == .export || workflow == .captureOneCatalog,
              [.awaitingResult, .awaitingVerification, .needsAttention].contains(phase) else { return self }
        var result = self
        result.phase = .failed
        return result
    }

    func outcomeEvent(context: JobLogEvent.Context = .init(), logStep: String? = nil) -> JobLogEvent {
        let severity: JobLogSeverity = switch phase {
        case .failed, .needsAttention: .error
        case .stopped, .awaitingResult, .awaitingVerification: .warning
        default: .info
        }
        let awaitingResult = phase == .awaitingResult || phase == .awaitingVerification
        var context = context
        context.action = context.action ?? titleOverride
        if let primary {
            context.transfer = .init(primary: primary, backup: backup, backupPath: backupDestination)
        }
        return JobLogEvent(jobID: id, workflow: workflow, severity: severity,
                           step: logStep ?? phase.title, message: message ?? progressLabel ?? headline,
                           affectedPath: destination, id: reportID ?? UUID(),
                           attention: awaitingResult ? .untilJobCompletes : nil,
                           context: context == .init() ? nil : context)
    }

    var showsProgressImmediately: Bool {
        workflow == .ingest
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
        case .export where phase.active: singular ? "photo prepared" : "photos prepared"
        case .export, .captureOneCatalog: singular ? "group accepted" : "groups accepted"
        case .printPhotos: singular ? "print segment accepted" : "print segments accepted"
        case .ingest where phase == .preparing: singular ? "photo checked" : "photos checked"
        case .ingest, .autoIngest, .copyPhotos: "copied"
        case .batchMetadata:
            "\(singular ? "photo" : "photos") \(phase == .checking ? "checked" : "saved")"
        case .saveMetadata, .embedMetadata: singular ? "file saved" : "files saved"
        default: singular ? "file done" : "files done"
        }
        return "\(progress.completed) of \(progress.total) \(units)"
    }

    static func transfer(_ summary: FileJobSummary, progress: TransferProgressUpdate?, phase: Phase, message: String? = nil,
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
        let workflow = summary.workflow
        return JobStatus(
            id: summary.id, workflow: workflow, phase: phase, progress: count,
            primary: primary, backup: backup, failedCount: live?.failedCount ?? summary.failedCount,
            destination: summary.primaryDirectory?.path, backupDestination: summary.backupDirectory?.path,
            message: message,
            canStop: phase == .running && [.ingest, .autoIngest, .copyPhotos, .rename].contains(workflow)
        )
    }

    /// The worker stops at the first unsuccessful handoff. A real failure
    /// survives Stop, but an outstanding confirmation alone is not a failure
    /// when the user stopped the command.
    static func exportPhase(_ record: ExportJobRecord?, command: ExportBatch.Result? = nil) -> Phase {
        if command?.problem != nil { return .failed }
        guard let record else { return command?.stopped == true ? .stopped : .failed }
        if record.groupOutcome == .failed || (!record.stoppedBeforeLaunch && record.failureReason != nil) { return .failed }
        if command?.stopped == true || record.stoppedBeforeLaunch || record.interruptedOnQuit == true
            || (record.cooperativeStopRequested == true && record.runnerReturned) { return .stopped }
        if command?.isSuccessful ?? record.hasConfirmedDelivery { return .done }
        return record.runnerReturned ? .failed : .awaitingResult
    }

    static func exportOutcome(_ record: ExportJobRecord, command: ExportBatch.Result? = nil) -> Self {
        let phase = exportPhase(record, command: command)
        let unattempted = record.stoppedBeforeLaunch ? record.pending : 0
        let count = "\(record.accepted) exported · \(record.failed) failed · \(record.pending - unattempted) uncertain · \(unattempted) unattempted"
        let message: String
        if record.stoppedBeforeLaunch {
            message = record.failureReason ?? count
        } else {
            let warning = record.deliveryUnknown ? "The exporter did not confirm the complete job." : nil
            message = [warning, record.failureReason, count].compactMap { $0 }.joined(separator: " ")
        }
        return JobStatus(id: record.commandID, workflow: .export, phase: phase,
                         destination: record.manifest.destination, message: message, reportID: record.commandID)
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
        jobActivityClock.observe { [weak self] in self?.activeJobStatuses(includingBriefMetadataJobs: true) ?? [] }
    }

    var activeTransferStatus: JobStatus? {
        guard transferTask != nil, let summary = currentJobSummary else { return nil }
        return .transfer(summary, progress: liveTransferProgress, phase: transferStopRequested ? .stopping : .running)
    }

    private func activeJobStatuses(includingBriefMetadataJobs: Bool = false) -> [JobStatus] {
        var statuses: [JobStatus] = []
        if let status = serverReview?.copyStatus { statuses.append(status) }
        if let waiting = serverReview?.waitingTrash { statuses += waiting }
        if let status = serverReview?.downloadStatus { statuses.append(status) }
        if let status = serverReview?.subfolderScan {
            statuses.append(status)
        } else if let tab = activeTab, let title = tab.isLoading ? "Reading folder" :
            tab.metadataLoading ? "Reading ratings and labels" : tab.customSortPending ? "Sorting photos" : nil {
            statuses.append(JobStatus(id: tab.id, workflow: .application, phase: .running, titleOverride: title))
        }
        statuses += readingFolderListings.map {
            JobStatus(id: $0.key, workflow: .application, phase: .running,
                      destination: $0.value, titleOverride: "Reading subfolders")
        }
        if let printJobStatus { statuses.append(printJobStatus) }
        if let status = serverReview?.previewHandoff?.status { statuses.append(status) }
        if let status = serverReview?.finderHandoff?.status { statuses.append(status) }
        for (index, request) in transferWorkflow.fileJobs.enumerated() {
            if request.status.id == serverReview?.copyStatus?.id { continue }
            var status = request.status
            status.canStop = status.phase != .stopping
            status.isQueued = index > 0
            statuses.append(status)
        }
        if let applicationMoveStatus { statuses.append(applicationMoveStatus) }
        if var status = reviewUndoProgress, includingBriefMetadataJobs || jobActivityClock.visibleIDs.contains(status.id) {
            status.canStop = reviewUndoTask != nil && status.phase != .stopping
            statuses.append(status)
        }
        for (index, request) in transferWorkflow.inlinePreparations.enumerated() {
            var status = request.status
            status.isQueued = transferTask != nil || index > 0
            statuses.append(status)
        }
        if let draft = dialog, let action = draft.acceptedAction {
            statuses.append(JobStatus(id: action.id, workflow: draft.rename ? .rename : .copyPhotos,
                                      phase: .preparing, destination: (draft.primary ?? draft.source)?.url.path))
        }
        if let activeTransferStatus {
            statuses.append(activeTransferStatus)
        } else if let draft = ingestDraft, draft.isStartingIngest, let request = draft.previewRequest {
            statuses.append(JobStatus(id: request, workflow: .ingest, phase: .preparing,
                                      progress: draft.committing ? nil : draft.ingestPreparationProgress,
                                      destination: draft.primary?.url.path,
                                      titleOverride: draft.committing ? "Starting copy…" : "Preparing ingest…"))
        }
        if let handoff = exports.serverHandoff { statuses.append(handoff) }
        if let activity = exports.activity {
            switch activity {
            case let .preparing(id, completed, total):
                let stopping = exports.stoppingPreparation
                statuses.append(JobStatus(id: id, workflow: .export, phase: stopping ? .stopping : .preparing,
                                          progress: .init(completed: completed, total: total),
                                          destination: exports.draft?.destination, canStop: !stopping))
            case let .sending(id, stopRequested):
                let record = exports.record(for: id)
                statuses.append(JobStatus(id: record?.commandID ?? id, workflow: .export, phase: stopRequested ? .stopping : .running,
                                          destination: record?.manifest.destination,
                                          message: exports.jobError(for: id), canStop: !stopRequested))
            }
        }
        if let server = serverReview {
            if let status = server.saveStatus, includingBriefMetadataJobs || jobActivityClock.visibleIDs.contains(status.id) {
                statuses.append(status)
            }
            for job in server.templateRuns {
                var status = job.execution.jobStatus
                status.isQueued = !job.started
                statuses.append(status)
            }
        }
        if let catalog = captureOneCatalogStatus { statuses.append(catalog) }
        for edit in metadataSaves.acceptedEdits {
            guard includingBriefMetadataJobs || jobActivityClock.visibleIDs.contains(edit.id) else { continue }
            var status = edit.jobStatus
            status.isQueued = metadataSaves.executing != edit.id
            statuses.append(status)
        }
        if includingBriefMetadataJobs {
            for write in metadataSaves.sidecarCheckWrites.values.sorted(by: { $0.capture.filename < $1.capture.filename }) {
                statuses.append(JobStatus(id: write.id, workflow: .saveMetadata, phase: .checking,
                                          destination: write.capture.sidecar.path,
                                          message: write.capture.filename, titleOverride: "Checking \(MetadataReadOrder.Source.sidecar.title)"))
            }
            let pending = Set(draftStore.pendingAutosaveIDs).subtracting(marksStore.pendingIDs)
            if !pending.isEmpty {
                let message = pending.count == 1 ? pending.first.flatMap { id in tabs.lazy.compactMap { $0.byID[id]?.filename }.first } : nil
                statuses.append(JobStatus(id: metadataSaves.queuedActivityID, workflow: .saveMetadata, phase: .preparing,
                                          message: message ?? "\(pending.count) photos pending", isQueued: true))
            }
        }
        return statuses
    }

    @discardableResult
    func showJobOutcome(_ status: JobStatus, context: JobLogEvent.Context = .init(), logStep: String? = nil) -> JobLogEvent {
        let event = presentJobOutcome(status, context: context, logStep: logStep)
        jobLog.record(event)
        return event
    }

    /// A delivery publishes this event together with its destination rows.
    func presentJobOutcome(_ status: JobStatus, context: JobLogEvent.Context = .init(), logStep: String? = nil) -> JobLogEvent {
        let status = status.terminalOutcome
        let event = status.outcomeEvent(context: context, logStep: logStep)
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
            if current.id == serverReview?.copyStatus?.id || serverReview?.waitingTrash.contains(where: { $0.id == current.id }) == true {
                serverReview?.stopCopy(current.id)
            } else if let index = transferWorkflow.fileJobs.firstIndex(where: { $0.status.id == current.id }) {
                transferWorkflow.fileJobs[index].status.phase = .stopping
                if index == 0 { cancelPhotoTransferConflict() }
                transferWorkflow.fileJobs[index].task.cancel()
            } else if exports.serverHandoff?.id == current.id {
                exports.serverHandoff?.phase = .stopping
                exports.serverHandoff?.canStop = false
                exports.applicationOpenTask?.cancel()
            } else if current.id == serverReview?.downloadStatus?.id {
                serverReview?.stopDownload()
            } else if current.id == serverReview?.subfolderScan?.id {
                serverReview?.stopReadingSubfolders()
            } else if let handoff = serverReview?.finderHandoff, current.id == handoff.status?.id {
                handoff.stop()
            } else if let handoff = serverReview?.previewHandoff, current.id == handoff.status?.id {
                handoff.stop()
            } else if current.id == reviewUndoProgress?.id {
                reviewUndoProgress?.phase = .stopping
                reviewUndoTask?.cancel()
            }
        case .printPhotos:
            printJobStatus?.phase = .stopping
            printJobStatus?.canStop = false
            printTask?.cancel()
        case .batchMetadata, .embedMetadata:
            if serverReview?.saveStatus?.id == current.id {
                serverReview?.saveStatus?.phase = .stopping
                serverReview?.saveStatus?.canStop = false
                return
            }
            if let job = serverReview?.templateRuns.first(where: { $0.execution.jobID == current.id }) {
                job.execution.stopRequested = true
                return
            }
            if let stopped = metadataSaves.requestStop(for: current.id),
               case let .embed(progress) = stopped.operation {
                recordJobLog(jobID: current.id, workflow: .embedMetadata, step: "Stop requested",
                             message: "Will stop after the current file is saved.", affectedPath: progress.destination)
            }
        case .ingest, .autoIngest, .copyPhotos, .rename:
            stopTransfer(id: current.id)
        default:
            break
        }
    }
}
