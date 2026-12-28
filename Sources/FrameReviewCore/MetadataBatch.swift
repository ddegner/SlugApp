import Foundation
import FrameReviewMetadata

extension MetadataProjectionRecipe {
    init(requesting patch: XMPPatch) {
        self.init(patch: patch, creatorSequence: nil, readerVersion: .current)
    }
}

/// Each target owns its original edit and the exact plan prepared for it.
public struct MetadataBatchTarget: Sendable {
    public let capture: PhotoCapture
    public let write: CaptureMetadataWritePlan
    public let edit: MetadataProjectionRecipe
    public var patch: XMPPatch { edit.patch }
    public let jpegImport: PairedJPEGMetadataImportPlan?

    public init(capture: PhotoCapture, write: CaptureMetadataWritePlan, patch: XMPPatch) {
        self.capture = capture
        self.write = write
        edit = .init(requesting: patch)
        jpegImport = nil
    }

    /// Keep the rendered values from the interrupted attempt. A later check
    /// must verify this exact sidecar before making the retry available.
    public func interruptedEmbedding(_ failure: XMPSidecarWriteFailure, jobID: UUID, folder: URL) -> PendingMetadataEmbedding? {
        guard failure.publication == .uncertain, let version = failure.intendedVersion else { return nil }
        let remaining = write.projections(for: failure.projection, version: version)
        guard !remaining.isEmpty else { return nil }
        return PendingMetadataEmbedding(id: jobID, folder: folder, captureID: capture.id,
                                        expectedImages: capture.files.filter { $0.kind.isImage },
                                        remaining: remaining, imageOnly: false, requestedEdit: edit)
    }

    public init(capture: PhotoCapture, jpegImport: PairedJPEGMetadataImportPlan) {
        self.capture = capture
        write = jpegImport.write
        edit = jpegImport.edit
        self.jpegImport = jpegImport
    }
}

public struct MetadataBatch: Sendable {
    public struct Outcome: Identifiable, Sendable {
        public enum Status: Sendable {
            case saved, unchanged, conflict, failed, unwritten, uncertain, partial
            public var needsAttention: Bool { self != .saved && self != .unchanged }
        }

        public let id: String
        public let filename: String
        public let status: Status
        public let detail: String?
        public let files: [(url: URL, outcome: OperationOutcome)]
        public let edit: MetadataProjectionRecipe?
        /// A failed projection belongs to this verified sidecar edit, even on retry.
        public let sidecarJob: UUID?
        public var affectedFile: URL? { files.first { $0.outcome != .verified }?.url }

        public init(_ capture: PhotoCapture, _ status: Status, _ detail: String? = nil,
             files: [(URL, OperationOutcome)], edit: MetadataProjectionRecipe? = nil, sidecarJob: UUID? = nil) {
            id = capture.id
            filename = capture.filename
            self.status = status
            self.detail = detail
            self.files = files
            self.edit = edit
            self.sidecarJob = sidecarJob
        }

        init(unwritten target: MetadataBatchTarget, error: (any Error)? = nil) {
            let conflict = (error as? XMPStoreError) == .conflict || (error as? XMPStoreError) == .sourceChanged
            self.init(target.capture, error == nil ? .unwritten : conflict ? .conflict : .failed,
                      error?.localizedDescription, files: target.write.destinationURLs.map { ($0, .unattempted) }, edit: target.edit)
        }

        init(_ capture: PhotoCapture, failure: MetadataProjectionFailure, sidecar: URL? = nil, edit: MetadataProjectionRecipe?) {
            let verified = [sidecar].compactMap { $0 } + failure.verified
            let remaining = failure.record.remaining.map { ($0.image.url, $0.image.url == failure.file ? failure.outcome : .unattempted) }
            let status: Status = switch failure.outcome {
            case .unattempted: .unwritten
            case .uncertain: .uncertain
            default: verified.isEmpty ? .failed : .partial
            }
            self.init(capture, status, failure.detail, files: verified.map { ($0, .verified) } + remaining, edit: edit,
                      sidecarJob: failure.record.imageOnly ? nil : failure.record.id)
        }
    }

    public struct Result: Sendable {
        public typealias Outcome = MetadataBatch.Outcome
        public let jobID: UUID
        public let locationWarning: String?
        public let outcomes: [Outcome]
        public let stopped: Bool
        public let preparationError: String?
        public var isSuccessful: Bool { !stopped && preparationError == nil && !outcomes.contains { $0.status.needsAttention } }

        public static func rejected(_ error: any Error, jobID: UUID, captures: [PhotoCapture],
                                    policy: MetadataWritePolicy, patch: XMPPatch? = nil,
                                    reviewed: [MetadataBatchTarget]? = nil) -> Self {
            let edit = patch.map { MetadataProjectionRecipe(requesting: $0) }
            let failingCaptureID = (error as? XMPStore.PlanningFailure)?.capture.id
            let outcomes = reviewed?.map { target in
                let detail = failingCaptureID == nil || failingCaptureID == target.capture.id ? error.localizedDescription : nil
                return Outcome(target.capture, .unwritten, detail,
                               files: target.write.destinationURLs.map { ($0, .unattempted) }, edit: target.edit)
            } ?? captures.map { capture in
                let detail = failingCaptureID == nil || failingCaptureID == capture.id ? error.localizedDescription : nil
                return Outcome(capture, .unwritten, detail,
                               files: policy.destinationURLs(for: capture).map { ($0, .unattempted) }, edit: edit)
            }
            let stopped = error is CancellationError
            return Self(jobID: jobID, outcomes: outcomes, stopped: stopped,
                        preparationError: stopped ? "Stopped before writing." : error.localizedDescription)
        }

        public static func stoppedEmbedding(jobID: UUID, captures: [PhotoCapture], format: MetadataEmbeddingFormat) -> Self {
            let outcomes = captures.map { capture in
                let url = format.member(of: capture)?.url ?? capture.primary.url
                return Outcome(capture, .unwritten, "Stopped before writing.", files: [(url, .unattempted)])
            }
            return Self(jobID: jobID, outcomes: outcomes, stopped: true, preparationError: "Stopped before writing.")
        }

        public init(jobID: UUID, locationWarning: String? = nil, outcomes: [Outcome], stopped: Bool = false,
                    preparationError: String? = nil) {
            self.jobID = jobID
            self.locationWarning = locationWarning
            self.outcomes = outcomes
            self.stopped = stopped
            self.preparationError = preparationError
        }
    }

    private let targets: [MetadataBatchTarget]
    private let reviewed: Bool
    private let writer: CaptureMetadataWriter

    public init(targets: [MetadataBatchTarget], reviewed: Bool, writer: CaptureMetadataWriter) {
        self.targets = targets
        self.reviewed = reviewed
        self.writer = writer
    }

    public enum Progress: Sendable {
        case checked(Int)
        case writing
        case committed(Int, CaptureMetadataSidecarResult)
        case projected(Int, CaptureMetadataSidecarResult, PhotoCapture)
        case verified(Int, CaptureMetadataSidecarResult)
        case failed(Int, Outcome, any Error)
    }

    /// A preview may have survived a user decision. A plan created by the
    /// current command goes directly to the writer's publication checks.
    public func run(
        jobID: UUID, locationWarning: String? = nil, stopped: @Sendable () -> Bool = { false },
        progress: @Sendable (Progress) async -> Void = { _ in }
    ) async -> Result {
        var outcomes: [Outcome] = []
        outcomes.reserveCapacity(targets.count)
        func finish(stopped: Bool = false) -> Result {
            outcomes.append(contentsOf: targets.dropFirst(outcomes.count).map { Outcome(unwritten: $0) })
            return Result(jobID: jobID, locationWarning: locationWarning, outcomes: outcomes, stopped: stopped)
        }

        if reviewed {
            for (index, target) in targets.enumerated() {
                if stopped() || Task.isCancelled { return finish(stopped: true) }
                do { try await writer.store.validate(target.write) }
                catch is CancellationError { return finish(stopped: true) }
                catch {
                    outcomes = targets.enumerated().map { Outcome(unwritten: $1, error: $0 == index ? error : nil) }
                    return finish()
                }
                if index.isMultiple(of: 16) { await progress(.checked(index + 1)) }
            }
        }
        await progress(.writing)
        for (index, target) in targets.enumerated() {
            if stopped() || Task.isCancelled { return finish(stopped: true) }
            let capture = target.capture
            let plan = target.write
            do {
                let (write, pending) = try await writer.commit(plan, for: capture, jobID: jobID, stopped: stopped)
                await progress(.committed(index, write))
                var changed = write.snapshot.version != plan.expectedVersion || write.imageFilesChanged
                if var pending {
                    pending.requestedEdit = target.edit
                    let current = write.publishingSidecar(in: capture, reviewed: capture)
                    let (updated, _) = try await writer.embed(pending, for: current, stopped: stopped)
                    await progress(.projected(index, write, updated))
                    changed = changed || updated != current
                }
                outcomes.append(Outcome(capture, changed ? .saved : .unchanged,
                                        files: plan.destinationURLs.map { ($0, .verified) }, edit: target.edit))
                await progress(.verified(index, write))
            } catch {
                let problem: Outcome
                if let failure = error as? MetadataProjectionFailure {
                    problem = Outcome(capture, failure: failure, sidecar: failure.record.imageOnly ? nil : plan.sidecar,
                                      edit: target.edit)
                } else if let failure = error as? XMPSidecarWriteFailure {
                    let reason = failure.underlyingError
                    let uncertain = failure.publication == .uncertain
                    if !uncertain, reason is CancellationError { return finish(stopped: true) }
                    let conflict = (reason as? XMPStoreError) == .conflict || (reason as? XMPStoreError) == .sourceChanged
                    let files = plan.destinationURLs.map { url -> (URL, OperationOutcome) in
                        (url, url == plan.sidecar ? (uncertain ? .uncertain : .failed) : .unattempted)
                    }
                    problem = Outcome(capture, uncertain ? .uncertain : conflict ? .conflict : .failed,
                                      reason.localizedDescription, files: files, edit: target.edit)
                } else if error is CancellationError {
                    return finish(stopped: true)
                } else {
                    problem = Outcome(unwritten: target, error: error)
                }
                outcomes.append(problem)
                await progress(.failed(index, problem, error))
                return finish(stopped: problem.status == .unwritten)
            }
        }
        return finish(stopped: stopped() || Task.isCancelled)
    }
}

extension XMPStore {
    public struct PlanningFailure: LocalizedError {
        public let capture: PhotoCapture
        public let cause: any Error
        public init(capture: PhotoCapture, cause: any Error) {
            self.capture = capture
            self.cause = cause
        }
        public var errorDescription: String? { cause.localizedDescription }
    }

    /// The edit is already accepted. Plan against the inputs at the head of
    /// the queue, then publish without a second review of those same plans.
    public func planEdits(_ patch: XMPPatch, to captures: [PhotoCapture], policy: MetadataWritePolicy,
                          readOrder: MetadataReadOrder) throws -> [MetadataBatchTarget] {
        try captures.map { capture in
            try Task.checkCancellation()
            do {
                let write = try planCaptureWrite(patch, to: capture, policy: policy, readOrder: readOrder)
                return MetadataBatchTarget(capture: capture, write: write, patch: patch)
            } catch is CancellationError { throw CancellationError() }
            catch { throw PlanningFailure(capture: capture, cause: error) }
        }
    }
}
