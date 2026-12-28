import Foundation
import FrameReviewCore
import Observation

extension ServerReview {
    func startBatchTemplate(input: MetadataBatchInput, preparation: MetadataTemplatePreparation,
                            run: MetadataTemplateRun, sequenceStart: Int) throws -> BatchTemplateExecution {
        guard let workspace, input.tab === tab, supportsBatchTemplates, canEdit else {
            throw BatchTemplateReviewError("Connect to a writable Slug Server to apply templates.")
        }
        let job = try ServerTemplateJob(input: input, preparation: preparation, run: run, sequenceStart: sequenceStart)
        let execution = job.execution
        let id = execution.jobID
        guard let task = enqueue(.edit, patch: XMPPatch(), keys: input.selected.map(\.id), job: id, template: job) else {
            throw BatchTemplateReviewError("Check the previous save before applying the template.")
        }
        templateRuns.append(job)
        workspace.recordJobLog(jobID: id, workflow: .batchMetadata, step: "Started",
                               message: "Checking \(execution.total) selected photos before writing metadata.",
                               affectedPath: execution.destination)
        execution.completion.followServerJob { [self] in
            await task.value
            templateRuns.removeAll { $0 === job }
            let result = job.result ?? job.interrupted(pending: pending == id, message: message)
            if result.preparationError != nil {
                await workspace.reportMetadataPreparationFailure(result, workflow: .batchMetadata, destination: input.lease.url)
            } else {
                await workspace.finishMetadataBatch(result, folder: input.lease.url, workflow: .batchMetadata)
            }
            return result
        }
        return execution
    }
}

/// One ordered command in the server save queue, including preparation.
/// Never pass a remote photo's URL to the local file or metadata readers.
@MainActor @Observable
final class ServerTemplateJob {
    let execution: BatchTemplateExecution
    let input: MetadataBatchInput
    private let preparation: MetadataTemplatePreparation
    private let run: MetadataTemplateRun
    private let sequence: FilenameSequence?
    private var warning: String?
    private var versions: [RemotePhotoVersion] = []
    private(set) var started = false
    private(set) var result: MetadataBatch.Result?

    init(input: MetadataBatchInput, preparation: MetadataTemplatePreparation, run: MetadataTemplateRun,
         sequenceStart: Int) throws {
        self.input = input
        self.preparation = preparation
        self.run = run
        execution = BatchTemplateExecution(total: input.selected.count, destination: input.lease.url.path)
        sequence = try preparation.batchSequence(start: sequenceStart, count: input.selected.count)
    }

    func prepare(_ photos: [RemotePhoto], workspace: Workspace, client: any ServerSession) async throws -> RemoteCommand {
        started = true
        versions = photos.map(RemotePhotoVersion.init)
        let captures = input.selected.compactMap { input.tab.byID[$0.id] }
        guard captures.count == versions.count else { throw SlugRefusal(reason: "Check the selected photos again.") }
        let order = input.readOrder.wire
        let allowed = input.lookupAllowed && workspace.preferences.automaticLocationLookupEnabled
        let gps = allowed && !preparation.requestedGPSFields.isEmpty
        var facts: [String: RemoteTemplateFacts] = [:]
        if preparation.needsCaptureDate || preparation.needsPlace {
            for start in stride(from: 0, to: versions.count, by: 12) {
                if execution.stopRequested { throw CancellationError() }
                let group = Array(versions[start..<min(start + 12, versions.count)])
                let request = RemoteCommand.templateFacts(targets: group, order: order,
                    captureDate: preparation.needsCaptureDate, place: preparation.needsPlace, gps: gps)
                guard case .templateFacts(let reply) = try await client.command(request) else {
                    throw SlugRefusal(reason: "Could not check the selected photos.")
                }
                for version in group {
                    guard let info = reply[version.id], !preparation.needsPlace || info.place != nil else {
                        throw SlugRefusal(reason: "Could not read the metadata needed by this template.")
                    }
                    facts[version.id] = info
                }
            }
        }
        do {
            let places = try await preparation.resolvePlaces(reports: facts.compactMapValues(\.place),
                lookupAllowed: allowed && workspace.preferences.automaticLocationLookupEnabled,
                resolver: workspace.makeMetadataLocationResolver(), stop: execution.shouldStop)
            let prepared = try await Self.buildCommand(
                captures, versions: versions, facts: facts, places: places, preparation: preparation,
                run: run, sequence: sequence, policy: input.policy, order: order, execution: execution)
            warning = prepared.warning
            if let warning {
                workspace.recordJobLog(jobID: execution.jobID, workflow: .batchMetadata, severity: .warning,
                                       step: "Template GPS", message: warning, affectedPath: execution.destination)
            }
            if execution.stopRequested { throw CancellationError() }
            return prepared.command
        } catch is CancellationError { throw CancellationError() }
        catch { throw SlugRefusal(reason: error.localizedDescription) }
    }

    @concurrent private static func buildCommand(
        _ captures: [PhotoCapture], versions: [RemotePhotoVersion], facts: [String: RemoteTemplateFacts],
        places: MetadataTemplatePlaces, preparation: MetadataTemplatePreparation, run: MetadataTemplateRun,
        sequence: FilenameSequence?, policy: MetadataWritePolicy, order: [String], execution: BatchTemplateExecution
    ) async throws -> (command: RemoteCommand, warning: String?) {
        var summary = IngestLocationSummary()
        var warnings = TemplateLocationWarnings()
        var entries = [(RemotePhotoVersion, XMPPatch?)]()
        for (offset, capture) in captures.enumerated() {
            if execution.shouldStop() { throw CancellationError() }
            let version = versions[offset]
            let info = facts[version.id]
            let date = info.map { CaptureTemplateDate(capture, facts: $0) }
            let prepared = try preparation.prepare(capture, run: run, sequence: sequence?.number(at: offset),
                date: date, report: info?.place, locations: places.results, summary: &summary)
            entries.append((version, prepared.patch))
            warnings.record(prepared.unresolved)
        }
        let template = try RemoteBatchTemplate(policy: policy, order: order, prepared: entries)
        let command = RemoteCommand.beginTemplate(job: execution.jobID, template: template)
        guard try JSONEncoder().encode(command).count <= SlugWire.maxFrame else {
            throw RemoteError("The template is too large. Apply it to fewer photos at a time.")
        }
        return (command, warnings.message(lookupAllowed: places.lookupAllowed, results: places.results))
    }

    func next(_ progress: RemoteTemplateProgress) throws -> RemoteCommand {
        guard progress.job == execution.jobID, progress.checked <= execution.total, progress.verified < execution.total,
              progress.checked >= execution.checked, progress.verified >= execution.verified,
              progress.checked > execution.checked || progress.verified > execution.verified else {
            throw SlugRefusal(reason: "Check the last Batch Template result before continuing.")
        }
        execution.checked = progress.checked
        execution.verified = progress.verified
        execution.isWriting = progress.checked == execution.total
        return .continueTemplate(progress: progress, stop: execution.stopRequested)
    }

    func receive(_ reply: RemoteResult) {
        let saved = Set(reply.saved)
        let outcomes = zip(input.selected, versions).map { capture, version -> MetadataBatch.Outcome in
            let status: MetadataBatch.Outcome.Status = switch reply.targets?[version.id]?.state {
            case .saved: .saved
            case .unchanged: .unchanged
            case .failed: .failed
            case .unattempted: .unwritten
            case .partial: .partial
            case .uncertain, nil: .uncertain
            }
            let names = reply.photos[version.id]?.files.map(\.name).filter(saved.contains) ?? []
            var files = names.map { (capture.directory.appendingPathComponent($0), OperationOutcome.verified) }
            if status.needsAttention {
                let state: OperationOutcome = status == .unwritten ? .unattempted : status == .uncertain ? .uncertain : .failed
                let url = status == .uncertain ? reply.uncertain.map { capture.directory.appendingPathComponent($0) } : nil
                files.append((url ?? capture.primary.url, state))
            }
            let detail = status.needsAttention && status != .unwritten ? reply.failures.first : nil
            return .init(capture, status, detail, files: files)
        }
        execution.verified = outcomes.count { !$0.status.needsAttention }
        result = .init(jobID: reply.job, locationWarning: warning, outcomes: outcomes, stopped: reply.stopped == true)
    }

    func interrupted(pending: Bool, message: String?) -> MetadataBatch.Result {
        let stopped = execution.stopRequested && !pending
        let detail = pending ? "Reconnect to check which files were saved." :
            (stopped ? "Stopped before writing." : message ?? "Check the previous save and try again.")
        let outcomes = input.selected.map {
            MetadataBatch.Outcome($0, pending ? .uncertain : .unwritten, detail,
                                  files: [($0.primary.url, pending ? .uncertain : .unattempted)])
        }
        return .init(jobID: execution.jobID, outcomes: outcomes, stopped: stopped, preparationError: pending ? nil : detail)
    }
}
