import Foundation
import FrameReviewCore
import Observation

/// One accepted instruction. Files, drafts, templates and history cannot
/// accidentally share a patch or inherit another command’s options.
@MainActor
enum ServerInstruction {
    case fields(ServerReview.SubmittedEdit)
    case mark(ReviewMarkValue)
    case toggleTag
    case clearTags
    case write(RemoteMetadataOperation)
    case template(ServerTemplateJob)
    case files(ServerFileRequest, openCopies: Bool = false)
    case history(ReviewHistoryDirection)

    var action: ServerReview.History {
        if case .history(let direction) = self { return direction == .undo ? .undo : .redo }
        return .edit
    }
    var fileRequest: ServerFileRequest? {
        if case .files(let request, _) = self { return request }
        return nil
    }
    var submitted: InspectorEdits? {
        if case .fields(let edit) = self { return edit.values }
        return nil
    }
    var historyName: String {
        switch self {
        case .files(let request, _): request.kind.title
        case .template: "Apply Caption Template"
        case .write(let operation): operation.historyName
        default: "metadata edit"
        }
    }
}

/// The original selection follows verified publications until its turn. A
/// separate Activity row also gives each instruction its own Stop target.
@MainActor @Observable
final class ServerCommand {
    let action: ServerReview.History
    let request: ServerImageRequest
    let files: RemoteFileJobKind?
    let operation: RemoteMetadataOperation?
    let template: ServerTemplateJob?
    let writesSidecar: Bool
    let destinationToken: UUID?
    let names: [String: String]
    var status: JobStatus
    var stopReceiving: (() -> Void)?

    init(job: UUID, instruction: ServerInstruction, selection: PhotoFileSelection,
         files: RemoteFileJobKind?, policy: MetadataWritePolicy, count: Int, queued: Bool) {
        action = instruction.action
        request = ServerImageRequest(selection, prefersPairedJPEG: false, wholeCapture: true)
        self.files = files
        if case .write(let value) = instruction { operation = value } else { operation = nil }
        if case .template(let value) = instruction { template = value } else { template = nil }
        if case .rename(let stems) = instruction.fileRequest {
            names = Dictionary(uniqueKeysWithValues: zip(selection.captures.map(\.id), stems))
        } else { names = [:] }
        destinationToken = instruction.fileRequest?.destinationToken
        writesSidecar = action == .edit && files == nil && operation == nil && (template?.input.policy ?? policy).writesSidecar
        let title = files?.title(for: action) ?? operation?.status(count: count) ??
            (action == .edit ? "Saving metadata" : (action == .undo ? "Undo metadata edit" : "Redo metadata edit"))
        status = JobStatus(id: job, workflow: files == nil ? .batchMetadata : .application,
                           phase: .checking, progress: count > 0 ? .init(completed: 0, total: count) : nil,
                           canStop: true, isQueued: queued, titleOverride: title)
    }

    var isMetadata: Bool { files == nil && template == nil }
    var stopping: Bool { status.phase == .stopping || template?.execution.stopRequested == true }

    func stop() {
        stopReceiving?()
        template?.execution.stopRequested = true
        status.phase = .stopping
        status.canStop = false
    }

    func run(_ command: RemoteCommand, on server: ServerReview, using client: any ServerSession,
             upload: RemoteUpload?) async throws -> RemoteResult {
        let job = status.id
        status.phase = .running
        status.canStop = files != nil || (status.progress?.total ?? 0) > 1
        var reply = try await client.command(command)
        var previous: RemoteMetadataProgress?
        while case .templateProgress(let cursor) = reply {
            let execution = template?.execution
            guard cursor.advances(job: job, after: previous, total: execution?.total ?? SlugWire.maxEditCount) else {
                throw SlugRefusal(reason: execution == nil ? "Check the last metadata save before continuing." :
                                    "Check the last Batch Template result before continuing.")
            }
            previous = cursor
            if let execution {
                execution.checked = cursor.checked
                execution.verified = cursor.verified
                execution.isWriting = cursor.checked == execution.total
            } else {
                let count = cursor.verified == 0 ? cursor.checked : cursor.verified
                status.progress = .init(completed: count, total: max(count, status.progress?.total ?? cursor.checked))
                if !stopping {
                    status.canStop = true
                    status.phase = cursor.verified == 0 ? .checking : .running
                    server.requestFields()
                }
            }
            reply = try await client.command(.continueTemplate(progress: cursor, stop: stopping))
        }
        while case .copyProgress(let cursor) = reply, cursor.job == job {
            status.progress = .init(completed: cursor.completed, total: cursor.total)
            if !stopping { status.phase = .running }
            if let upload {
                reply = try await sendUpload(upload, progress: cursor, client: client)
            } else {
                reply = try await client.command(.continueCopy(progress: cursor, stop: stopping))
            }
        }
        return try reply.result(for: job)
    }
}

extension RemoteMetadataProgress {
    func advances(job: UUID, after prior: Self?, total: Int) -> Bool {
        let checkedBefore = prior?.checked ?? 0
        let verifiedBefore = prior?.verified ?? 0
        return self.job == job && checked <= total && verified < total &&
            checked >= checkedBefore && verified >= verifiedBefore &&
            (checked > checkedBefore || verified > verifiedBefore)
    }
}

extension RemoteReply {
    func result(for job: UUID) throws -> RemoteResult {
        guard case .result(let outcome) = self, outcome.job == job else { throw RemoteError("Save status unknown.") }
        return outcome
    }
}

extension RemoteTarget.State {
    var verified: Bool { self == .saved || self == .unchanged }
}

extension RemoteResult {
    /// Older receipts lack individual target states. For those only,
    /// retain the original all-or-nothing rule for the returned photos.
    func acceptsMetadata(for id: String) -> Bool {
        guard let targets else { return failures.isEmpty }
        return targets[id]?.state.verified == true
    }
}
