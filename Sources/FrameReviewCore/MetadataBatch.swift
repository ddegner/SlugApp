import Foundation

/// Each target owns its original edit and the exact plan prepared for it.
public struct MetadataBatchTarget: Sendable {
    public let capture: PhotoCapture
    public let write: CaptureMetadataWritePlan
    public let patch: XMPPatch
    public let jpegImport: PairedJPEGMetadataImportPlan?

    public init(capture: PhotoCapture, write: CaptureMetadataWritePlan, patch: XMPPatch,
                jpegImport: PairedJPEGMetadataImportPlan? = nil) {
        self.capture = capture
        self.write = write
        self.patch = patch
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
        public let affectedFile: URL?

        private let attempted: Bool

        public init(_ capture: PhotoCapture, _ status: Status, _ detail: String? = nil,
                    file: URL? = nil, attempted: Bool = false) {
            id = capture.id
            filename = capture.filename
            self.status = status
            self.detail = detail
            affectedFile = file
            self.attempted = attempted
        }

        /// Publication stops on the first unresolved destination. Checks before
        /// publication do not count as attempts to write any member.
        public func files(in plan: CaptureMetadataWritePlan) -> [(URL, OperationOutcome)] {
            var next: OperationOutcome = attempted ? .verified : .unattempted
            return plan.destinationURLs.map { url in
                if attempted, url == affectedFile {
                    next = .unattempted
                    if status == .unwritten { return (url, .unattempted) }
                    return (url, status == .uncertain ? .uncertain : .failed)
                }
                return (url, next)
            }
        }
    }

    public struct Result: Sendable {
        public typealias Outcome = MetadataBatch.Outcome
        public let jobID: UUID
        public let locationWarning: String?
        public let outcomes: [Outcome]
        public let stopped: Bool
        public var isSuccessful: Bool { !stopped && !outcomes.contains { $0.status.needsAttention } }

        public init(jobID: UUID, locationWarning: String?, outcomes: [Outcome], stopped: Bool) {
            self.jobID = jobID
            self.locationWarning = locationWarning
            self.outcomes = outcomes
            self.stopped = stopped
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
        case failed(Int, any Error)
    }

    /// A preview may have survived a user decision. A plan created by the
    /// current command goes directly to the writer's publication checks.
    public func run(
        individualID: UUID? = nil, locationWarning: String? = nil,
        stopped: @Sendable () -> Bool = { false },
        progress: @Sendable (Progress) async -> Void = { _ in }
    ) async throws -> Result {
        let journal = writer.changes?.batch
        guard let id = journal?.id ?? individualID, journal != nil || targets.count == 1 else {
            throw XMPStoreError.invalidLocation
        }
        let store = writer.store
        if reviewed {
            for (index, target) in targets.enumerated() {
                if stopped() { throw CancellationError() }
                do { try await store.validate(target.write) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    let results = targets.map { item in
                        item.capture.id == target.capture.id ? failure(target, error, attempted: false) : Outcome(item.capture, .unwritten)
                    }
                    return Result(jobID: id, locationWarning: locationWarning, outcomes: results, stopped: false)
                }
                if index.isMultiple(of: 16) { await progress(.checked(index + 1)) }
            }
        }
        if stopped() { throw CancellationError() }
        if let journal { try await store.prepareBatch(journal, plans: targets.map(\.write)) }
        await progress(.writing)
        var outcomes: [Outcome] = []
        outcomes.reserveCapacity(targets.count)
        func finish(stopped: Bool = false) -> Result {
            outcomes.append(contentsOf: targets.dropFirst(outcomes.count).map { Outcome($0.capture, .unwritten) })
            return Result(jobID: id, locationWarning: locationWarning, outcomes: outcomes, stopped: stopped)
        }

        for (index, target) in targets.enumerated() {
            if stopped() || Task.isCancelled { return finish(stopped: true) }
            let capture = target.capture
            if let journal {
                do { try await store.startBatchTarget(index, in: journal) }
                catch {
                    outcomes.append(Outcome(capture, .unwritten, error.localizedDescription))
                    return finish()
                }
                if stopped() || Task.isCancelled { return finish(stopped: true) }
            }
            do {
                let (write, pending) = try await writer.commit(target.write, for: capture, jobID: id, stopped: stopped)
                await progress(.committed(index, write))
                let current = write.publishingSidecar(in: capture, reviewed: capture)
                let embedded = await writer.embed(pending, for: current, stopped: stopped)
                if pending != nil { await progress(.projected(index, write, embedded.capture)) }
                if let issue = embedded.failure { throw issue }
                let changed = write.snapshot.version != target.write.expectedVersion || write.imageFilesChanged || embedded.capture != current
                outcomes.append(Outcome(capture, changed ? .saved : .unchanged, attempted: true))
                await progress(.verified(index, write))
            } catch is CancellationError {
                return finish(stopped: true)
            } catch {
                let problem = failure(target, error, attempted: true)
                outcomes.append(problem)
                await progress(.failed(index, error))
                return finish(stopped: problem.status == .unwritten)
            }
        }
        return finish(stopped: stopped() || Task.isCancelled)
    }

    private func failure(_ target: MetadataBatchTarget, _ error: any Error, attempted: Bool) -> Outcome {
        let capture = target.capture
        if let failure = error as? MetadataProjectionOutcome.Failure {
            if failure.stopped { return Outcome(capture, .unwritten, file: failure.file, attempted: true) }
            let known: Outcome.Status = failure.record.imageOnly == true ? .failed : .partial
            return Outcome(capture, failure.uncertain ? .uncertain : known, failure.detail, file: failure.file, attempted: true)
        }
        if error is CaptureMetadataWriter.ReadbackFailure {
            return Outcome(capture, .uncertain, error.localizedDescription, attempted: true)
        }
        let sidecar = error as? XMPSidecarWriteFailure
        let reason = sidecar?.underlyingError ?? error
        if reason is CancellationError, sidecar?.publication != .uncertain {
            return Outcome(capture, .unwritten, file: target.write.destinationURLs.first, attempted: attempted)
        }
        let conflict = (reason as? XMPStoreError) == .conflict || (reason as? XMPStoreError) == .sourceChanged
        let status: Outcome.Status = sidecar?.publication == .uncertain ? .uncertain : (conflict ? .conflict : .failed)
        return Outcome(capture, status, reason.localizedDescription, file: target.write.destinationURLs.first, attempted: attempted)
    }
}

extension XMPStore {
    public struct PlanningFailure: LocalizedError {
        public let capture: PhotoCapture
        public let cause: any Error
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
