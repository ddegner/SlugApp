import Foundation
import FrameReviewCore
import Observation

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

    init(job: UUID, action: ServerReview.History, selection: PhotoFileSelection,
         files: RemoteFileJobKind?, operation: RemoteMetadataOperation?, template: ServerTemplateJob?,
         names: [String: String], destinationToken: UUID?, policy: MetadataWritePolicy,
         count: Int, queued: Bool) {
        self.action = action
        request = ServerImageRequest(selection, prefersPairedJPEG: false, wholeCapture: true)
        self.files = files
        self.operation = operation
        self.template = template
        self.names = names
        self.destinationToken = destinationToken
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
}
