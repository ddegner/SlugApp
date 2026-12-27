import Foundation
import FrameReviewMetadata
import os

/// A handle or a file operation needs the actual result even if its caller
/// cancels. A queued edit can stop waiting without cancelling its predecessor.
private final class MetadataCompletion<Value: Sendable>: Sendable {
    private struct State {
        var result: Value?
        var waiters: [CheckedContinuation<Value, Never>] = []
        var dependencies: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    var result: Value? { lock.withLock { $0.result } }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let result = lock.withLock { state -> Value? in
                if state.result == nil { state.waiters.append(continuation) }
                return state.result
            }
            if let result { continuation.resume(returning: result) }
        }
    }

    func waitUnlessCancelled() async {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let done = lock.withLock { state in
                    if state.result != nil || Task.isCancelled { return true }
                    state.dependencies[token] = continuation
                    return false
                }
                if done { continuation.resume() }
            }
        } onCancel: {
            let waiter = self.lock.withLock { $0.dependencies.removeValue(forKey: token) }
            waiter?.resume()
        }
    }

    func finish(_ result: Value) {
        let pending = lock.withLock { state in
            let pending = state
            state = State(result: result)
            return pending
        }
        for waiter in pending.waiters { waiter.resume(returning: result) }
        for waiter in pending.dependencies.values { waiter.resume() }
    }
}

extension MetadataWorker {
    public final class JobHandle: Sendable {
        public let id: UUID
        private let job: AdmittedJob
        private let stop: @Sendable () -> Void

        init(job: AdmittedJob, worker: MetadataWorker) {
            id = job.id
            self.job = job
            stop = { [weak worker, id = job.id] in _ = worker?.requestStop(for: id) }
        }

        /// Read the worker's current targets, including verified renames and revisions.
        public var captures: [PhotoCapture] { job.captures }
        public var result: MetadataBatch.Result? { job.result }
        public var stopRequested: Bool { job.stopRequested }
        public func wait() async -> MetadataBatch.Result { await job.waitForResult() }
        public func requestStop() { stop() }
    }

    final class SidecarCheckReservation: Sendable {
        let captureID: String
        private let completion = MetadataCompletion<Void>()

        init(captureID: String) { self.captureID = captureID }
        func wait() async { await completion.wait() }
        func waitUnlessCancelled() async { await completion.waitUnlessCancelled() }
        func finish() { completion.finish(()) }
    }

    final class AdmittedJob: Sendable {
        let id: UUID
        let tagIntent: TagIntentBox?
        private let projects: @Sendable (PhotoFile, PhotoCapture) -> Bool
        private let completion = MetadataCompletion<MetadataBatch.Result>()
        private let lock: OSAllocatedUnfairLock<JobState>

        private struct JobState {
            var captures: [PhotoCapture]
            var positions: [String: Int]
            var baseline: XMPSnapshot?
            var pasteExpectedVersion: XMPVersion?
            var barrierIDs: Set<UUID> = []
            var stopRequested = false
            var cancelledWhileQueued = false
            var task: Task<Void, Never>?
        }

        init(id: UUID, captures: [PhotoCapture], tagIntent: TagIntentBox?,
             baseline: XMPSnapshot?, pasteExpectedVersion: XMPVersion?,
             writesImage: @escaping @Sendable (PhotoFile, PhotoCapture) -> Bool) {
            self.id = id
            self.tagIntent = tagIntent
            projects = writesImage
            let positions = Dictionary(captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            lock = OSAllocatedUnfairLock(initialState: JobState(
                captures: captures, positions: positions,
                baseline: baseline, pasteExpectedVersion: pasteExpectedVersion
            ))
        }

        var captures: [PhotoCapture] { lock.withLock { $0.captures } }
        var captureIDs: Set<String> { lock.withLock { Set($0.positions.keys) } }
        var baseline: XMPSnapshot? { lock.withLock { $0.baseline } }
        var pasteExpectedVersion: XMPVersion? { lock.withLock { $0.pasteExpectedVersion } }

        func setBarrierIDs(_ ids: Set<UUID>) { lock.withLock { $0.barrierIDs = ids } }
        func waitsOnBarrier(_ id: UUID) -> Bool { lock.withLock { $0.barrierIDs.contains(id) } }

        func advanceBaseline(from previous: XMPVersion, to snapshot: XMPSnapshot) {
            lock.withLock { state in
                if state.baseline?.version == previous { state.baseline = snapshot }
                if state.pasteExpectedVersion == previous { state.pasteExpectedVersion = snapshot.version }
            }
        }

        var stopRequested: Bool { lock.withLock { $0.stopRequested } }
        var cancelledWhileQueued: Bool { lock.withLock { $0.cancelledWhileQueued } }

        // Admission is visible before the task exists. Either side of this
        // handshake can notice a queued Stop and cancel the task.
        func setTask(_ task: Task<Void, Never>) {
            let cancel = lock.withLock { state in
                state.task = task
                return state.cancelledWhileQueued
            }
            if cancel { task.cancel() }
        }

        func requestStop(queued: Bool) -> Task<Void, Never>? {
            lock.withLock { state in
                state.stopRequested = true
                state.cancelledWhileQueued = queued
                return queued ? state.task : nil
            }
        }

        func writesImage(_ image: PhotoFile, _ capture: PhotoCapture) -> Bool {
            contains(capture.id) && projects(image, capture)
        }

        func contains(_ id: String) -> Bool { lock.withLock { $0.positions[id] != nil } }

        func followRename(_ moves: [String: PhotoCapture]) {
            lock.withLock { state in
                for (oldID, photo) in moves {
                    if let idx = state.positions[oldID] { state.captures[idx] = photo }
                }
                state.positions = Dictionary(state.captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            }
        }

        func advance(_ id: String, updating update: @Sendable (PhotoCapture) -> PhotoCapture) -> Bool {
            lock.withLock { state in
                guard let idx = state.positions[id] else { return false }
                let updated = update(state.captures[idx])
                state.captures[idx] = updated
                if updated.id != id {
                    state.positions[id] = nil
                    state.positions[updated.id] = idx
                    return true
                }
                return false
            }
        }

        var result: MetadataBatch.Result? { completion.result }
        func waitForResult() async -> MetadataBatch.Result { await completion.wait() }
        func waitUnlessCancelled() async { await completion.waitUnlessCancelled() }
        func finish(with result: MetadataBatch.Result) { completion.finish(result) }
    }
}
