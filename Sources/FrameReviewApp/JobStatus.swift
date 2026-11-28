import Foundation
import FrameReviewCore

extension JobLogWorkflow {
    init(_ summary: FileJobSummary) {
        if summary.kind == .rename { self = .rename }
        else if summary.isPhotoCopy { self = .copyPhotos }
        else { self = .ingest }
    }

    var runningTitle: String {
        switch self {
        case .ingest: "Ingesting"
        case .copyPhotos: "Copying photos"
        case .rename: "Renaming"
        case .export: "Exporting"
        case .captureOneCatalog: "Creating Capture One catalog"
        case .batchMetadata: "Applying metadata"
        case .embedMetadata: "Embedding metadata"
        default: rawValue
        }
    }
}

struct JobStatus: Equatable, Identifiable {
    enum Phase: Equatable {
        case preparing, checking, running, stopping, done, stopped, awaitingResult, awaitingVerification, needsAttention

        var title: String {
            switch self {
            case .preparing: "Preparing"
            case .checking: "Checking"
            case .running: "Running"
            case .stopping: "Stop requested"
            case .done: "Done"
            case .stopped: "Stopped"
            case .awaitingResult: "Awaiting export result"
            case .awaitingVerification: "Awaiting verification"
            case .needsAttention: "Needs attention"
            }
        }

        var active: Bool {
            switch self {
            case .preparing, .checking, .running, .stopping: true
            case .done, .stopped, .awaitingResult, .awaitingVerification, .needsAttention: false
            }
        }
    }

    struct Count: Equatable {
        let completed: Int
        let total: Int
    }

    let id: UUID
    let workflow: JobLogWorkflow
    let phase: Phase
    var progress: Count?
    var primary: Count?
    var backup: Count?
    var destination: String?
    var backupDestination: String?
    var message: String?
    var canStop = false

    var headline: String {
        if phase == .running { return workflow.runningTitle }
        if phase == .awaitingResult { return phase.title }
        return "\(workflow.rawValue) · \(phase.title)"
    }

    var progressLabel: String? {
        guard let progress else { return nil }
        let singular = progress.total == 1
        let units = switch workflow {
        case .export: singular ? "photo prepared" : "photos prepared"
        case .batchMetadata: "\(singular ? "frame" : "frames") \(phase == .checking ? "checked" : "verified")"
        default: singular ? "file verified" : "files verified"
        }
        return "\(progress.completed) of \(progress.total) \(units)"
    }

    static func transfer(_ summary: FileJobSummary, progress: LiveTransferProgress?, phase: Phase, message: String? = nil) -> Self {
        let live = progress.flatMap { $0.jobID == summary.id ? $0 : nil }
        let count = Count(completed: live?.completedCount ?? summary.completedCount, total: live?.totalCount ?? summary.totalCount)
        return JobStatus(
            id: summary.id, workflow: JobLogWorkflow(summary), phase: phase, progress: count,
            primary: live.map { Count(completed: $0.primary.completed, total: $0.primary.total) },
            backup: live.flatMap { $0.backup.total > 0 ? Count(completed: $0.backup.completed, total: $0.backup.total) : nil },
            destination: summary.primaryDirectory?.path, backupDestination: summary.backupDirectory?.path,
            message: message, canStop: phase == .running
        )
    }

    static func exportOutcome(_ record: ExportJobRecord) -> Self {
        let phase: Phase
        if record.accepted == record.manifest.captures.count, record.runnerReturned, record.message == nil {
            phase = .done
        } else if record.refusedBeforeLaunch == true {
            phase = .needsAttention
        } else if record.stoppedBeforeLaunch || record.interruptedOnQuit == true {
            phase = .stopped
        } else if record.failed > 0 || record.message != nil {
            phase = .needsAttention
        } else if record.cooperativeStopRequested == true, record.runnerReturned {
            phase = .stopped
        } else {
            phase = .awaitingResult
        }
        let count = "\(record.accepted) exported · \(record.failed) failed · \(record.pending) pending"
        return JobStatus(id: record.id, workflow: .export, phase: phase,
                         destination: record.manifest.destination, message: record.message ?? count)
    }
}

extension Workspace {
    var displayedJobStatus: JobStatus? { displayedJobStatuses.first }

    var displayedJobStatuses: [JobStatus] {
        let active = activeJobStatuses
        let activeIDs = Set(active.map(\.id))
        return active + jobOutcomes.filter { !activeIDs.contains($0.id) }
    }

    private var activeJobStatuses: [JobStatus] {
        var statuses: [JobStatus] = []
        if runningTransfer, let summary = currentJobSummary {
            statuses.append(.transfer(summary, progress: liveTransferProgress, phase: transferStopRequested ? .stopping : .running))
        }
        if let activity = exports.activity {
            switch activity {
            case let .preparing(id, completed, total):
                statuses.append(JobStatus(id: id, workflow: .export, phase: .preparing,
                                          progress: .init(completed: completed, total: total),
                                          destination: exports.draft?.destination, canStop: true))
            case let .checkingRetry(id):
                if let record = exports.records.first(where: { $0.id == id }) {
                    statuses.append(JobStatus(id: record.id, workflow: .export, phase: .checking,
                                              destination: record.manifest.destination, canStop: true))
                }
            case let .sending(id, stopRequested):
                statuses.append(JobStatus(id: id, workflow: .export, phase: stopRequested ? .stopping : .running,
                                          destination: exports.records.first { $0.id == id }?.manifest.destination,
                                          message: exports.jobError(for: id), canStop: !stopRequested))
            }
        }
        if let catalog = captureOneCatalogStatus { statuses.append(catalog) }
        if let embedding = metadataEmbeddingProgress { statuses.append(embedding.jobStatus) }
        statuses.append(contentsOf: batchTemplateExecutions.reversed().map(\.jobStatus))
        return statuses
    }

    func showJobOutcome(_ status: JobStatus) {
        let severity: JobLogSeverity = switch status.phase {
        case .needsAttention: .error
        case .stopped, .awaitingResult, .awaitingVerification: .warning
        default: .info
        }
        recordJobLog(jobID: status.id, workflow: status.workflow, severity: severity, step: status.phase.title,
                     message: status.message ?? status.progressLabel ?? status.headline, affectedPath: status.destination)
        jobOutcomeExpirations.removeValue(forKey: status.id)?.cancel()
        jobOutcomes.removeAll { $0.id == status.id }
        jobOutcomes.insert(status, at: 0)
        guard status.phase == .done else { return }
        jobOutcomeExpirations[status.id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            guard !Task.isCancelled, let self, self.jobOutcomes.contains(status) else { return }
            self.jobOutcomes.removeAll { $0.id == status.id }
            self.jobOutcomeExpirations.removeValue(forKey: status.id)
        }
    }

    func dismissJobOutcome(_ id: UUID) {
        jobOutcomeExpirations.removeValue(forKey: id)?.cancel()
        jobOutcomes.removeAll { $0.id == id }
        if currentJobSummary?.id == id { operationMessage = nil }
    }

    func stopJob(_ status: JobStatus) {
        guard let current = activeJobStatuses.first(where: { $0.id == status.id }), current.canStop else { return }
        switch current.workflow {
        case .export:
            Task { await exports.stop(jobID: current.id) }
        case .embedMetadata:
            stopMetadataEmbedding(jobID: status.id)
        case .ingest, .copyPhotos, .rename:
            stopTransfer()
        default:
            break
        }
    }
}
