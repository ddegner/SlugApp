import Foundation
import FrameReviewMetadata
import os

/// Headless metadata execution queue owned by `FrameReviewCore`.
///
/// Reserving a job, sidecar check, or file barrier is strictly synchronous under
/// an unfair lock, guaranteeing acceptance order before the first async suspension.
/// Only one job holds the writer slot through verification and Undo recording,
/// while independent GPS/location preparation and read-only sidecar checks run
/// outside that slot once earlier overlapping dependencies allow.
public final class MetadataWorker: Sendable {
    public enum FileAccess: Equatable, Sendable {
        case read, journal, image(pairedJPEG: Bool), editorialSnapshot, removal

        public var pairedJPEG: Bool? {
            if case .image(let choice) = self { return choice }
            return nil
        }

        public var readsMetadata: Bool {
            pairedJPEG == nil && self != .editorialSnapshot
        }
    }

    public final class FileBarrier: Sendable {
        public let id = UUID()
        public let access: FileAccess
        public let roots: [URL]
        public let transferID: UUID?
        private let lock = OSAllocatedUnfairLock(initialState: State())

        private struct Waiter {
            let captureIDs: Set<String>?
            let continuation: CheckedContinuation<Void, Never>
        }

        private struct State {
            var captures: [PhotoCapture] = []
            var positions: [String: Int] = [:]
            var explicitSources: [URL]?
            var narrowed = false
            var problem: String?
            var failedRenames: Set<String> = []
            var earlierBarriers: [FileBarrier] = []
            var earlierJobs: [AdmittedJob] = []
            var earlierChecks: [SidecarCheckReservation] = []
            var waiters: [UUID: Waiter]? = [:]
        }

        public var captures: [PhotoCapture] { lock.withLock { $0.captures } }
        public var explicitSources: [URL]? { lock.withLock { $0.explicitSources } }
        public var problem: String? { lock.withLock { $0.problem } }
        public var captureIDs: Set<String> { lock.withLock { Set($0.positions.keys) } }
        public var failedRenames: Set<String> {
            get { lock.withLock { $0.failedRenames } }
            set { lock.withLock { $0.failedRenames = newValue } }
        }
        public var hasEarlierDependencies: Bool {
            lock.withLock { !$0.earlierBarriers.isEmpty || !$0.earlierJobs.isEmpty || !$0.earlierChecks.isEmpty }
        }
        public var earlierTransferIDs: Set<UUID> {
            lock.withLock { Set($0.earlierBarriers.compactMap(\.transferID)) }
        }
        public var earlierBarriers: [FileBarrier] { lock.withLock { $0.earlierBarriers } }
        fileprivate var earlierJobs: [AdmittedJob] { lock.withLock { $0.earlierJobs } }
        fileprivate var earlierChecks: [SidecarCheckReservation] { lock.withLock { $0.earlierChecks } }

        fileprivate init(
            captures: [PhotoCapture], access: FileAccess, roots: [URL], transferID: UUID?,
            problem: String?, explicitFiles: Bool, earlierBarriers: [FileBarrier],
            admissions: [AdmittedJob], earlierChecks: [SidecarCheckReservation]
        ) {
            self.access = access
            self.roots = roots
            self.transferID = transferID
            lock.withLock { state in
                state.captures = captures
                state.positions = Dictionary(captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
                state.explicitSources = explicitFiles ? captures.map(\.primary.url) : nil
                state.problem = problem
                state.earlierBarriers = earlierBarriers
                state.earlierChecks = earlierChecks
            }
            let earlierJobs = access.pairedJPEG == nil ? admissions : admissions.filter(overlaps)
            lock.withLock { $0.earlierJobs = earlierJobs }
        }

        public func includes(_ id: String) -> Bool {
            lock.withLock { $0.positions[id] != nil }
                || roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
        }

        fileprivate func overlaps(_ job: AdmittedJob) -> Bool {
            if let pairedJPEG = access.pairedJPEG {
                let current = lock.withLock { $0.captures }
                return current.contains { capture in
                    let image = Self.reviewImage(for: capture, pairedJPEG: pairedJPEG)
                    return job.writesImage(image, capture)
                }
            }
            return job.captureIDs.contains(where: includes)
        }

        public static func reviewImage(for capture: PhotoCapture, pairedJPEG: Bool) -> PhotoFile {
            pairedJPEG ? (capture.raster ?? capture.primary) : capture.primary
        }

        public func insertFailedRename(_ id: String) {
            lock.withLock { _ = $0.failedRenames.insert(id) }
        }

        public func updateCaptures(_ updated: [PhotoCapture]) {
            lock.withLock { state in
                state.captures = updated
                state.positions = Dictionary(updated.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
                if state.explicitSources != nil {
                    state.explicitSources = updated.map(\.primary.url)
                }
            }
        }

        fileprivate func dependsOnBarrier(_ targetID: UUID) -> Bool {
            if id == targetID { return true }
            let earlier = lock.withLock { $0.earlierBarriers }
            return earlier.contains { $0.dependsOnBarrier(targetID) }
        }

        fileprivate func addEarlierJob(_ job: AdmittedJob) {
            lock.withLock { state in
                if !state.earlierJobs.contains(where: { $0.id == job.id }) {
                    state.earlierJobs.append(job)
                }
            }
        }

        fileprivate func narrow(to exact: [PhotoCapture], problem: String?) -> [CheckedContinuation<Void, Never>] {
            let exactIDs = Set(exact.map(\.id))
            let roots = self.roots
            @Sendable func includesExact(_ id: String) -> Bool {
                exactIDs.contains(id) || roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
            }
            return lock.withLock { state in
                state.narrowed = true
                state.captures = exact
                state.positions = Dictionary(exact.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
                if state.explicitSources != nil {
                    state.explicitSources = exact.map(\.primary.url)
                }
                state.problem = problem
                state.earlierBarriers = state.earlierBarriers.filter { existing in
                    (access == .journal && existing.access == .journal)
                        || exactIDs.contains(where: existing.includes)
                        || existing.captureIDs.contains { id in roots.contains { PhotoLibrary.captureID(id, isWithin: $0) } }
                }
                state.earlierChecks = state.earlierChecks.filter { includesExact($0.captureID) }
                if let pairedJPEG = access.pairedJPEG {
                    state.earlierJobs = state.earlierJobs.filter { job in
                        exact.contains { job.writesImage(Self.reviewImage(for: $0, pairedJPEG: pairedJPEG), $0) }
                    }
                } else {
                    state.earlierJobs = state.earlierJobs.filter { $0.captureIDs.contains(where: includesExact) }
                }
                // Wake any waiter whose targets are no longer covered by this narrowed barrier.
                var released: [CheckedContinuation<Void, Never>] = []
                if var waiters = state.waiters {
                    for (token, waiter) in waiters {
                        if let waiterIDs = waiter.captureIDs, !waiterIDs.contains(where: includesExact) {
                            waiters.removeValue(forKey: token)
                            released.append(waiter.continuation)
                        }
                    }
                    state.waiters = waiters
                }
                return released
            }
        }

        public func followRename(_ moves: [String: PhotoCapture]) {
            lock.withLock { state in
                let updated = state.captures.map { moves[$0.id] ?? $0 }
                guard updated != state.captures else { return }
                let next = Dictionary(updated.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
                guard next.count == updated.count else { return }
                state.captures = updated
                state.positions = next
            }
        }

        public func advance(_ id: String, updating update: @Sendable (PhotoCapture) -> PhotoCapture) {
            lock.withLock { state in
                guard let index = state.positions[id] else { return }
                let previous = state.captures[index]
                let updated = update(previous)
                guard updated != previous else { return }
                if updated.id != id {
                    guard state.positions[updated.id] == nil, previous.primary == updated.primary else { return }
                    state.positions[id] = nil
                    state.positions[updated.id] = index
                }
                state.captures[index] = updated
            }
        }

        public func wait(for captureIDs: Set<String>? = nil) async {
            let token = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow = lock.withLock { state -> Bool in
                        guard state.waiters != nil, !Task.isCancelled else { return true }
                        // Narrowing can happen before the queued task first runs.
                        if state.narrowed, let captureIDs, !captureIDs.contains(where: { id in
                            state.positions[id] != nil || roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
                        }) { return true }
                        state.waiters?[token] = Waiter(captureIDs: captureIDs, continuation: continuation)
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: { [weak self] in
                self?.cancelWaiter(token)
            }
        }

        private func cancelWaiter(_ token: UUID) {
            let waiter = lock.withLock { $0.waiters?.removeValue(forKey: token) }
            waiter?.continuation.resume()
        }

        fileprivate func finish() {
            let waiting = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                let list = state.waiters.map { $0.values.map(\.continuation) } ?? []
                state.waiters = nil
                return list
            }
            for continuation in waiting { continuation.resume() }
        }
    }

    private struct Admission {
        let barriers: [FileBarrier]
        let checks: [SidecarCheckReservation]
        let predecessors: [AdmittedJob]
        let tags: [TagIntentBox?]
        let claimedWriter: Bool

        func waitForDependencies(of job: AdmittedJob) async {
            for barrier in barriers {
                if job.cancelledWhileQueued { return }
                await barrier.wait(for: job.captureIDs)
            }
            for check in checks {
                if job.cancelledWhileQueued { return }
                await check.waitUnlessCancelled()
            }
            for earlier in predecessors {
                if job.cancelledWhileQueued { return }
                await earlier.waitUnlessCancelled()
            }
        }
    }

    private struct CoordinatorState {
        var writer: AdmittedJob?
        var queue: [AdmittedJob] = []
        var photoAdmissions: [String: [AdmittedJob]] = [:]
        var ready: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]
        var barriers: [UUID: FileBarrier] = [:]
        var generations: [String: Int] = [:]
        var failedWrites: [String: [URL: MetadataWriteIssue]] = [:]
        var pendingEmbeddings: [UUID: PendingMetadataEmbedding] = [:]
        var interruptedSidecars: [String: InterruptedSidecarWrite] = [:]
        var sidecarChecks: [String: SidecarCheckReservation] = [:]
        var exchanges: [ObjectIdentifier: MetadataExchange] = [:]
        var observers: [UUID: AsyncStream<MetadataWorkerEvent>.Continuation] = [:]

        func jobs(for ids: Set<String>, before position: Int? = nil) -> [AdmittedJob] {
            guard !queue.isEmpty else { return [] }
            let end = position ?? queue.endIndex
            if end == queue.endIndex, ids.count == 1, let id = ids.first {
                return photoAdmissions[id] ?? []
            }
            var matches = Set<ObjectIdentifier>()
            for id in ids {
                for job in photoAdmissions[id] ?? [] { matches.insert(ObjectIdentifier(job)) }
            }
            guard !matches.isEmpty else { return [] }
            return queue[..<end].filter { matches.contains(ObjectIdentifier($0)) }
        }

        /// Both views use the same order. A draft flushed before a file
        /// command must precede the edits already waiting for that command.
        mutating func admit(_ job: AdmittedJob, preparing: Bool, aheadOfBarrier ahead: UUID?) -> Admission {
            let dependencies = barriers.values.filter { barrier in
                if let ahead, barrier.dependsOnBarrier(ahead) { return false }
                return barrier.overlaps(job)
            }
            job.setBarrierIDs(Set(dependencies.map(\.id)))
            if let ahead { barriers[ahead]?.addEarlierJob(job) }
            let ids = job.captureIDs
            let checks = sidecarChecks.values.filter { ids.contains($0.captureID) }
            let tags = job.tagIntent == nil ? [] : job.captures.map { photo in
                photoAdmissions[photo.id]?.last { $0.tagIntent != nil }?.tagIntent
            }
            let position = ahead.flatMap { id in queue.firstIndex { $0.waitsOnBarrier(id) } } ?? queue.endIndex
            let predecessors = preparing ? jobs(for: ids, before: position) : []
            queue.insert(job, at: position)
            for id in ids {
                generations[id, default: 0] += 1
                if position == queue.count - 1 {
                    photoAdmissions[id, default: []].append(job)
                } else {
                    photoAdmissions[id] = queue.filter { $0.contains(id) }
                }
            }
            let immediate = !preparing && dependencies.isEmpty && checks.isEmpty && claimWriter(for: job)
            return Admission(barriers: dependencies, checks: checks, predecessors: predecessors,
                             tags: tags, claimedWriter: immediate)
        }

        /// A blocked batch holds its place on every photo it touches. Only
        /// the first live job on *all* its photos can take the writer.
        mutating func claimWriter(for job: AdmittedJob) -> Bool {
            guard writer == nil, !job.cancelledWhileQueued else { return false }
            if queue.first !== job {
                for id in job.captureIDs {
                    if let first = photoAdmissions[id]?.first(where: { !$0.cancelledWhileQueued }), first !== job {
                        return false
                    }
                }
            }
            writer = job
            return true
        }

        mutating func nextWriter() -> CheckedContinuation<Void, Never>? {
            guard writer == nil, !ready.isEmpty else { return nil }
            for job in queue where ready[ObjectIdentifier(job)] != nil {
                if claimWriter(for: job) { return ready.removeValue(forKey: ObjectIdentifier(job)) }
            }
            return nil
        }

        mutating func release(_ job: AdmittedJob) -> Set<String> {
            if let index = queue.firstIndex(where: { $0 === job }) { queue.remove(at: index) }
            var released = Set<String>()
            for id in job.captureIDs {
                photoAdmissions[id]?.removeAll { $0 === job }
                if photoAdmissions[id]?.isEmpty == true {
                    photoAdmissions[id] = nil
                    released.insert(id)
                }
            }
            return released
        }

        // Only regrouping and rename can change an ID. Ordinary metadata
        // publications update just the indexed jobs for that photograph.
        mutating func rebuildPhotoIndex() {
            photoAdmissions.removeAll(keepingCapacity: true)
            for job in queue {
                for id in job.captureIDs { photoAdmissions[id, default: []].append(job) }
            }
        }
    }

    public let store: XMPStore
    public let images: XMPStore
    private let state = OSAllocatedUnfairLock(initialState: CoordinatorState())

    public init(store: XMPStore = XMPStore(), images: XMPStore = XMPStore(qos: .utility)) {
        self.store = store
        self.images = images
    }

    /// Subscribe to non-blocking progress and lifecycle events. A missing or slow
    /// observer never delays completion, verification, or reservation release.
    public func events() -> AsyncStream<MetadataWorkerEvent> {
        let token = UUID()
        return AsyncStream { continuation in
            state.withLock { $0.observers[token] = continuation }
            continuation.onTermination = { [weak self] _ in
                _ = self?.state.withLock { $0.observers.removeValue(forKey: token) }
            }
        }
    }

    func emit(_ event: @autoclosure () -> MetadataWorkerEvent) {
        let continuations = state.withLock { $0.observers.values }
        guard !continuations.isEmpty else { return }
        let event = event()
        for continuation in continuations {
            continuation.yield(event)
        }
    }

    // MARK: - Inspection & Reservations

    public var hasWork: Bool {
        state.withLock { $0.writer != nil || !$0.queue.isEmpty || !$0.sidecarChecks.isEmpty }
    }

    public var executingWriterID: UUID? {
        state.withLock { $0.writer?.id }
    }

    public var activeJobIDs: [UUID] {
        state.withLock { $0.queue.map(\.id) }
    }

    public func hasAdmission(for captureID: String) -> Bool {
        state.withLock { $0.photoAdmissions[captureID] != nil }
    }

    public func latestJobID(for captureID: String) -> UUID? {
        state.withLock { $0.photoAdmissions[captureID]?.last?.id }
    }

    public func jobWritesImage(jobID: UUID, image: PhotoFile, in capture: PhotoCapture) -> Bool {
        state.withLock { state in
            state.photoAdmissions[capture.id]?.first(where: { $0.id == jobID })?.writesImage(image, capture) ?? false
        }
    }

    public func hasSidecarCheck(for captureID: String) -> Bool {
        state.withLock { $0.sidecarChecks[captureID] != nil }
    }

    public func generation(for captureID: String) -> Int {
        state.withLock { $0.generations[captureID, default: 0] }
    }

    public func allGenerations() -> [String: Int] {
        state.withLock { $0.generations }
    }

    @discardableResult
    public func advanceGeneration(for captureID: String) -> Int {
        state.withLock { state in
            state.generations[captureID, default: 0] += 1
            return state.generations[captureID, default: 0]
        }
    }

    public func failedWrites(for captureID: String) -> [URL: MetadataWriteIssue] {
        state.withLock { $0.failedWrites[captureID] ?? [:] }
    }

    public func allPendingEmbeddings() -> [UUID: PendingMetadataEmbedding] {
        state.withLock { $0.pendingEmbeddings }
    }

    public func allInterruptedSidecars() -> [String: InterruptedSidecarWrite] {
        state.withLock { $0.interruptedSidecars }
    }

    public func interruptedSidecar(for captureID: String) -> InterruptedSidecarWrite? {
        state.withLock { $0.interruptedSidecars[captureID] }
    }

    public func retryableEmbedding(for capture: PhotoCapture, sidecarVersion: XMPVersion? = nil) -> PendingMetadataEmbedding? {
        state.withLock { state in
            let issues = state.failedWrites[capture.id] ?? [:]
            return state.pendingEmbeddings.values.first {
                $0.canRetry(for: capture, sidecarVersion: sidecarVersion, in: issues)
            }
        }
    }

    /// Synchronize Undo/Redo restored failure state back into the worker's authoritative tables.
    public func syncFailedWrites(_ issues: [URL: MetadataWriteIssue], for captureID: String) {
        state.withLock { state in
            state.failedWrites[captureID] = issues.isEmpty ? nil : issues
        }
    }

    public func reconcileRetries(_ records: [UUID: PendingMetadataEmbedding], for captureID: String) {
        state.withLock { state in
            let issues = state.failedWrites[captureID] ?? [:]
            for (jobID, record) in records where record.captureID == captureID {
                var retry = record
                retry.remaining = record.remaining.filter { record.stillOwes($0, in: issues) }
                state.pendingEmbeddings[jobID] = retry.remaining.isEmpty ? nil : retry
            }
        }
    }

    public func recordRejectedEdit(_ patch: XMPPatch, for capture: PhotoCapture, policy: MetadataWritePolicy, reason: String) {
        state.withLock { state in
            recordWriteLocked(&state, fields: patch.writtenTemplateFields, for: capture.id,
                              files: policy.destinationURLs(for: capture).map { ($0, .unattempted) },
                              message: reason, sidecarJob: nil, embeddedSavedMetadata: false)
        }
    }

    public func followPhoto(from oldID: String, to photo: PhotoCapture) {
        state.withLock { state in
            for (jobID, record) in state.pendingEmbeddings where record.captureID == oldID {
                state.pendingEmbeddings[jobID]?.followRegroupedPhoto(photo)
            }
            if var interrupted = state.interruptedSidecars.removeValue(forKey: oldID) {
                interrupted.capture = photo
                state.interruptedSidecars[photo.id] = interrupted
            }
            if let issues = state.failedWrites.removeValue(forKey: oldID) {
                state.failedWrites[photo.id] = issues
            }
        }
    }

    public func drainWrites() async {
        while true {
            enum Pending {
                case job(AdmittedJob)
                case check(SidecarCheckReservation)
            }
            let next: Pending? = state.withLock { state in
                if let first = state.writer ?? state.queue.first {
                    return .job(first)
                }
                if let check = state.sidecarChecks.values.first {
                    return .check(check)
                }
                return nil
            }
            guard let next else { return }
            switch next {
            case .job(let job): _ = await job.waitForResult()
            case .check(let check): await check.wait()
            }
        }
    }

    // MARK: - Staged Exchange Protection & Rename Tracking

    @discardableResult
    public func beginExchange(_ exchange: MetadataExchange = MetadataExchange()) -> MetadataExchange {
        state.withLock { $0.exchanges[ObjectIdentifier(exchange)] = exchange }
        return exchange
    }

    public func finishExchange(_ exchange: MetadataExchange) -> Bool {
        state.withLock { state in
            state.exchanges.removeValue(forKey: ObjectIdentifier(exchange))
            return state.exchanges.isEmpty
        }
    }

    public func retainingStagedFiles(in captures: [PhotoCapture], previousByID: [String: PhotoCapture]) -> [PhotoCapture]? {
        let activeExchanges = state.withLock { Array($0.exchanges.values) }
        guard !activeExchanges.isEmpty else { return nil }
        var visible = captures
        var changed = false
        for exchange in activeExchanges {
            guard let staged = exchange.staged else { continue }
            for index in visible.indices {
                let capture = visible[index]
                guard let previous = previousByID[capture.id],
                      let prior = staged.retainingOriginal(in: capture, from: previous) else { continue }
                visible[index] = prior
                changed = true
                break
            }
        }
        return changed ? visible : nil
    }

    public func followRename(_ moves: [String: PhotoCapture], excludingBarrier sourceBarrierID: UUID? = nil) {
        guard !moves.isEmpty else { return }
        state.withLock { state in
            for barrier in state.barriers.values where barrier.id != sourceBarrierID {
                barrier.followRename(moves)
            }
            if moves.keys.contains(where: { state.photoAdmissions[$0] != nil }) {
                for job in state.queue where moves.keys.contains(where: job.contains) {
                    job.followRename(moves)
                }
                state.rebuildPhotoIndex()
            }
            for (oldID, photo) in moves {
                if let issues = state.failedWrites.removeValue(forKey: oldID) {
                    state.failedWrites[photo.id] = issues
                }
                if var interrupted = state.interruptedSidecars.removeValue(forKey: oldID) {
                    interrupted.capture = photo
                    state.interruptedSidecars[photo.id] = interrupted
                }
                for (jobID, record) in state.pendingEmbeddings where record.captureID == oldID {
                    state.pendingEmbeddings[jobID]?.followRegroupedPhoto(photo)
                }
            }
        }
    }

    public func advanceCapture(_ id: String, updating update: @escaping @Sendable (PhotoCapture) -> PhotoCapture) {
        state.withLock { state in
            advanceCaptureLocked(&state, id: id, updating: update)
        }
    }

    private func advanceCaptureLocked(_ state: inout CoordinatorState, id: String, updating update: @Sendable (PhotoCapture) -> PhotoCapture) {
        var regrouped = false
        for job in state.photoAdmissions[id] ?? [] where job !== state.writer {
            if job.advance(id, updating: update) { regrouped = true }
        }
        if regrouped { state.rebuildPhotoIndex() }
        for barrier in state.barriers.values {
            barrier.advance(id, updating: update)
        }
    }

    // MARK: - File Barriers

    /// Synchronously freezes all earlier overlapping jobs, checks, and barriers before the first suspension.
    public func acceptFileBarrier(
        captures: [PhotoCapture], access: FileAccess = .read, roots: [URL] = [],
        transferID: UUID? = nil, problem: String? = nil, explicitFiles: Bool = false
    ) -> FileBarrier {
        state.withLock { state in
            var ids = Set(captures.map(\.id))
            if !roots.isEmpty {
                ids.formUnion(state.photoAdmissions.keys.filter { id in
                    roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
                })
                ids.formUnion(state.sidecarChecks.keys.filter { id in
                    roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
                })
            }
            let earlierBarriers = state.barriers.values.filter { existing in
                (access == .journal && existing.access == .journal)
                    || ids.contains(where: existing.includes)
                    || existing.captureIDs.contains { id in roots.contains { PhotoLibrary.captureID(id, isWithin: $0) } }
            }
            let earlierChecks = access.readsMetadata ? state.sidecarChecks.values.filter { ids.contains($0.captureID) } : []
            let registered = FileBarrier(
                captures: captures, access: access, roots: roots, transferID: transferID,
                problem: problem, explicitFiles: explicitFiles, earlierBarriers: earlierBarriers,
                admissions: state.jobs(for: ids), earlierChecks: earlierChecks
            )
            state.barriers[registered.id] = registered
            return registered
        }
    }

    /// Waits for all preceding barriers, sidecar checks, and metadata writes that overlapped `barrier`
    /// at acceptance, then performs off-main-actor image revision verification for `.image` barriers.
    public func awaitFileBarrier(_ barrier: FileBarrier) async throws {
        if let problem = barrier.problem {
            throw MetadataPlanningError(problem)
        }
        for prior in barrier.earlierBarriers {
            try Task.checkCancellation()
            await prior.wait()
            if let photo = barrier.captures.first(where: { prior.failedRenames.contains($0.id) }) {
                throw MetadataPlanningError("\(photo.filename). The earlier rename did not finish. Review the name before continuing.")
            }
        }
        if let original = barrier.explicitSources, original != barrier.captures.map(\.primary.url) {
            throw MetadataPlanningError("A supplied file moved. Check the source files before continuing.")
        }
        for check in barrier.earlierChecks {
            try Task.checkCancellation()
            await check.wait()
        }
        for job in barrier.earlierJobs {
            _ = await job.waitForResult()
        }
        try Task.checkCancellation()
        if let pairedJPEG = barrier.access.pairedJPEG {
            for photo in barrier.captures {
                let image = FileBarrier.reviewImage(for: photo, pairedJPEG: pairedJPEG)
                if let failed = failedWrites(for: photo.id)[image.url] {
                    throw MetadataPlanningError(failed.message)
                }
                let last = barrier.earlierJobs.last { $0.writesImage(image, photo) }
                if let outcome = last?.result?.outcomes.first(where: { $0.id == photo.id }),
                   outcome.files.first(where: { $0.url == image.url })?.outcome != .verified {
                    throw MetadataPlanningError("Couldn’t confirm the metadata for \(image.url.lastPathComponent).")
                }
                guard image.isCurrent() else { throw FileOperationError.changed(image.url) }
            }
            return
        }
        var required = barrier.captureIDs
        if !barrier.roots.isEmpty {
            for job in barrier.earlierJobs {
                required.formUnion(job.captureIDs.filter { barrier.includes($0) })
            }
        }
        for job in barrier.earlierJobs.reversed() {
            guard let result = job.result else { throw CancellationError() }
            for outcome in result.outcomes where required.remove(outcome.id) != nil {
                if outcome.status.needsAttention && outcome.status != .partial {
                    throw MetadataPlanningError("\(outcome.filename). \(outcome.detail ?? "The metadata save did not finish.")")
                }
            }
        }
    }

    public func narrowFileBarrier(
        _ barrier: FileBarrier, to exact: [PhotoCapture], problem: String?
    ) {
        let releasedWaiters = state.withLock { _ in barrier.narrow(to: exact, problem: problem) }
        for waiter in releasedWaiters { waiter.resume() }
    }

    public func finishFileBarrier(_ barrier: FileBarrier) {
        _ = state.withLock { $0.barriers.removeValue(forKey: barrier.id) }
        barrier.finish()
    }

    // MARK: - Core Scheduling Engine

    /// Stop a queued wait or preparation immediately. An active writer
    /// observes Stop only at safe publication boundaries.
    @discardableResult
    public func requestStop(for id: UUID) -> Bool {
        let action = state.withLock { state -> (Task<Void, Never>?, CheckedContinuation<Void, Never>?, CheckedContinuation<Void, Never>?)? in
            guard let job = state.queue.first(where: { $0.id == id }) else { return nil }
            let task = job.requestStop(queued: state.writer !== job)
            let waiting = state.ready.removeValue(forKey: ObjectIdentifier(job))
            return (task, waiting, state.nextWriter())
        }
        guard let (task, waiting, next) = action else { return false }
        emit(.stopping(jobID: id))
        task?.cancel()
        waiting?.resume()
        next?.resume()
        return true
    }

    private func acquireWriter(for job: AdmittedJob) async {
        await withCheckedContinuation { continuation in
            let resume = state.withLock { state in
                if job.cancelledWhileQueued || state.claimWriter(for: job) { return true }
                state.ready[ObjectIdentifier(job)] = continuation
                return false
            }
            if resume { continuation.resume() }
        }
    }

    /// Shared synchronous admission + out-of-slot preparation + single-writer execution engine.
    @discardableResult
    public func enqueue<Prepared: Sendable>(
        id: UUID = UUID(),
        captures: [PhotoCapture],
        writesImage: @escaping @Sendable (PhotoFile, PhotoCapture) -> Bool,
        tagIntent: TagIntentBox? = nil,
        embeddedSavedMetadata: Bool = false,
        initialBaseline: XMPSnapshot? = nil,
        initialPasteExpectedVersion: XMPVersion? = nil,
        aheadOfBarrier: UUID? = nil,
        prepare: (@Sendable ([PhotoCapture], [TagIntentBox?], @escaping @Sendable () -> Bool) async throws -> Prepared)? = nil,
        execute: @escaping @Sendable ([PhotoCapture], Prepared?, [TagIntentBox?], @escaping @Sendable () -> Bool) async -> MetadataBatch.Result,
        failedPreparation: @escaping @Sendable (Error, [PhotoCapture]) -> MetadataBatch.Result,
        stoppedWhileQueued: (@Sendable ([PhotoCapture]) -> MetadataBatch.Result)? = nil,
        hooks: MetadataWriteHooks = .init()
    ) -> JobHandle {
        let job = AdmittedJob(id: id, captures: captures, tagIntent: tagIntent,
                              baseline: initialBaseline, pasteExpectedVersion: initialPasteExpectedVersion,
                              writesImage: writesImage)
        let admission = state.withLock { $0.admit(job, preparing: prepare != nil, aheadOfBarrier: aheadOfBarrier) }
        emit(.queued(jobID: id, captureIDs: captures.map(\.id)))

        let task = Task<Void, Never> { [self] in
            func stopped() -> MetadataBatch.Result {
                stoppedWhileQueued?(job.captures) ?? failedPreparation(CancellationError(), job.captures)
            }
            await admission.waitForDependencies(of: job)
            let result: MetadataBatch.Result
            let cancelledWhileQueued: Bool
            do {
                var prepared: Prepared?
                if let prepare, !job.cancelledWhileQueued {
                    emit(.preparing(jobID: id))
                    prepared = try await prepare(job.captures, admission.tags) { job.stopRequested }
                }
                if !admission.claimedWriter { await acquireWriter(for: job) }
                cancelledWhileQueued = job.cancelledWhileQueued
                if cancelledWhileQueued {
                    result = stopped()

                } else {
                    if !admission.claimedWriter { await hooks.onWritingStart?() }
                    emit(.writing(jobID: id))
                    result = await execute(job.captures, prepared, admission.tags) { job.stopRequested }
                }
            } catch {
                cancelledWhileQueued = false
                result = error is CancellationError || job.stopRequested
                    ? stopped()
                    : failedPreparation(error, job.captures)

            }

            settleResult(result, embeddedSavedMetadata: embeddedSavedMetadata)
            // Release photo reservations before notifying the app. The writer
            // stays occupied through history recording and failure handling.
            let released = state.withLock { $0.release(job) }
            await hooks.onFinished?(result, released, cancelledWhileQueued)
            let next = state.withLock { state in
                if state.writer === job { state.writer = nil }
                return state.nextWriter()
            }
            next?.resume()
            job.finish(with: result)
            emit(.finished(result))
        }
        job.setTask(task)
        return JobHandle(job: job, worker: self)
    }

    /// Read-only interrupted-sidecar verification running outside the single-writer slot.
    /// Depends solely on the retained grant, original capture identity, and exact disk proof.
    /// Atomically reserves ownership and file dependencies before starting async work,
    /// validates record ownership before advancing captures, and releases only its own reservation.
    public func verifyInterruptedSidecar(
        _ write: InterruptedSidecarWrite,
        readOrder: MetadataReadOrder = .default
    ) -> Task<Result<VerifiedSidecarOutcome, Error>, Never> {
        let id = write.capture.id
        let reservation = SidecarCheckReservation(captureID: id)
        let admission: (barriers: [FileBarrier], earlierJobs: [AdmittedJob])? = state.withLock { state in
            guard state.interruptedSidecars[id]?.id == write.id, state.sidecarChecks[id] == nil else { return nil }
            let barriers = state.barriers.values.filter { $0.includes(id) }
            let earlierJobs = state.photoAdmissions[id] ?? []
            state.sidecarChecks[id] = reservation
            state.generations[id, default: 0] += 1
            return (barriers, earlierJobs)
        }
        guard let admission else {
            return Task { .failure(XMPStoreError.sourceChanged) }
        }
        emit(.sidecarCheckStarted(jobID: write.id, captureID: id))
        return Task<Result<VerifiedSidecarOutcome, Error>, Never> { [self] in
            defer {
                state.withLock { state in
                    if state.sidecarChecks[id] === reservation {
                        state.sidecarChecks.removeValue(forKey: id)
                    }
                }
                reservation.finish()
            }
            do {
                for barrier in admission.barriers { await barrier.wait() }
                for job in admission.earlierJobs { _ = await job.waitForResult() }
                guard state.withLock({ $0.interruptedSidecars[id]?.id == write.id }) else {
                    throw XMPStoreError.sourceChanged
                }
                let proof = try await store.verifyInterruptedSidecar(for: write.capture, intended: write.intendedVersion,
                                                                     readOrder: readOrder)
                let currentSidecar = write.capture.files.first { $0.kind == .xmp }
                let update: @Sendable (PhotoCapture) -> PhotoCapture = { $0.publishingSidecar(proof.sidecar, replacing: currentSidecar) }
                let verified = update(write.capture)

                let committed: (ok: Bool, remaining: PendingMetadataEmbedding?) = state.withLock { state in
                    guard state.interruptedSidecars[id]?.id == write.id else { return (false, nil) }
                    state.interruptedSidecars.removeValue(forKey: id)
                    advanceCaptureLocked(&state, id: id, updating: update)
                    let images = write.embedding?.remaining.map(\.image.url) ?? []
                    recordWriteLocked(
                        &state, fields: write.fields, for: id,
                        files: [(write.capture.sidecar, .verified)] + images.map { ($0, .unattempted) },
                        message: nil, sidecarJob: write.id, embeddedSavedMetadata: false
                    )
                    if var embedding = write.embedding {
                        let issues = state.failedWrites[id] ?? [:]
                        embedding.remaining = embedding.remaining.filter { embedding.stillOwes($0, in: issues) }
                        if !embedding.remaining.isEmpty {
                            state.pendingEmbeddings[write.id] = embedding
                            return (true, embedding)
                        }
                    }
                    return (true, nil)
                }
                guard committed.ok else { throw XMPStoreError.sourceChanged }
                emit(.sidecarCheckFinished(jobID: write.id, captureID: id, verified: true, error: nil))
                return .success(VerifiedSidecarOutcome(capture: verified, proof: proof, remainingEmbedding: committed.remaining))
            } catch {
                emit(.sidecarCheckFinished(jobID: write.id, captureID: id, verified: false, error: error.localizedDescription))
                return .failure(error)
            }
        }
    }

    // MARK: - Internal Execution & Settlement Helpers

    /// Advance only currently queued successor jobs whose expected version matches `previous`.
    /// A pre-barrier save also advances edits waiting behind that barrier.
    private func advanceQueuedBaselines(
        for captureID: String, afterJobID: UUID, from previous: XMPVersion, to snapshot: XMPSnapshot
    ) {
        state.withLock { state in
            guard let list = state.photoAdmissions[captureID],
                  let pos = list.firstIndex(where: { $0.id == afterJobID })
            else { return }
            for job in list.dropFirst(pos + 1) {
                job.advanceBaseline(from: previous, to: snapshot)
            }
        }
    }

    func currentInspectorBaselines(
        for jobID: UUID, fallbackBaseline: XMPSnapshot, fallbackPasteExpected: XMPVersion?
    ) -> (XMPSnapshot, XMPVersion?) {
        state.withLock { state in
            guard let job = state.writer, job.id == jobID else {
                return (fallbackBaseline, fallbackPasteExpected)
            }
            return (job.baseline ?? fallbackBaseline, job.pasteExpectedVersion ?? fallbackPasteExpected)
        }
    }

    func makeWriter(
        folder: URL, jobID: UUID, recorder: MetadataChangeRecorder?, hooks: MetadataWriteHooks
    ) -> CaptureMetadataWriter {
        CaptureMetadataWriter(store: store, images: images, folder: folder, recordingChanges: recorder) { [self] event in
            switch event {
            case .sidecar(let capture, let commit):
                advanceCapture(capture.id) { commit.publishingSidecar(in: $0, reviewed: capture) }
                await hooks.onSidecar?(capture, commit)
                emit(.sidecarCommitted(jobID: jobID, capture: capture, result: commit))
            case .preparingImages:
                await hooks.onPreparingImages?()
            case .exchanging(let exchange):
                beginExchange(exchange)
                await hooks.onExchanging?(exchange)
            case .finished(let exchange, let capture, let original, let updated):
                let drained = finishExchange(exchange)
                if let updated {
                    advanceCapture(capture.id) { $0.replacingFile(original, with: updated) }
                    emit(.imageProjected(jobID: jobID, capture: capture, original: original, updated: updated))
                }
                await hooks.onImageFinished?(exchange, capture, original, updated, drained)
            }
        }
    }

    func runBatch(
        jobID: UUID, targets: [MetadataBatchTarget], folder: URL, reviewed: Bool,
        locationWarning: String? = nil, recorder: MetadataChangeRecorder?,
        stopped: @escaping @Sendable () -> Bool, batch: Bool,
        writtenDraftValue: XMPMetadata? = nil, hooks: MetadataWriteHooks
    ) async -> MetadataBatch.Result {
        let writer = makeWriter(folder: folder, jobID: jobID, recorder: recorder, hooks: hooks)
        let job = MetadataBatch(targets: targets, reviewed: reviewed, writer: writer)
        let total = targets.count
        return await job.run(jobID: jobID, locationWarning: locationWarning, stopped: stopped) { [self] event in
            switch event {
            case .checked(let count):
                emit(.checking(jobID: jobID, completed: count, total: total))
            case .writing:
                emit(.writing(jobID: jobID))
            case .committed(let index, let write):
                advanceQueuedBaselines(for: targets[index].capture.id, afterJobID: jobID,
                                       from: write.previousVersion, to: write.snapshot)
            case .projected:
                break
            case .verified(let index, _):
                emit(.targetVerified(jobID: jobID, captureID: targets[index].capture.id, completed: index + 1, total: total))
            case .failed(let index, let outcome, let error):
                await recordFailure(error, outcome: outcome, target: targets[index], jobID: jobID,
                                    folder: folder, batch: batch, writtenDraftValue: writtenDraftValue, hooks: hooks)
            }
            await hooks.onBatchProgress?(event, targets)
        }
    }

    public func destinationBlock(for capture: PhotoCapture, writesImage: @Sendable (PhotoFile) -> Bool) -> String? {
        state.withLock { state in
            if state.interruptedSidecars[capture.id] != nil {
                return InterruptedSidecarWrite.message
            }
            guard let issues = state.failedWrites[capture.id] else { return nil }
            for file in capture.files where file.kind.isImage && issues[file.url]?.publicationUncertain == true && writesImage(file) {
                return "Check the unconfirmed write to \(file.url.lastPathComponent) in Log."
            }
            return nil
        }
    }

    func retainRetry(_ failure: MetadataProjectionFailure) {
        state.withLock { state in
            let record = failure.record
            state.pendingEmbeddings[record.id] = failure.canRetry ? record : nil
        }
    }

    private func recordFailure(
        _ error: any Error, outcome: MetadataBatch.Outcome, target: MetadataBatchTarget,
        jobID: UUID, folder: URL, batch: Bool, writtenDraftValue: XMPMetadata?, hooks: MetadataWriteHooks
    ) async {
        if let failure = error as? MetadataProjectionFailure {
            retainRetry(failure)
            await hooks.onRetryRetained?(failure)
        } else if let failure = error as? XMPSidecarWriteFailure, let intended = failure.intendedVersion,
                  outcome.status == .uncertain {
            let record = InterruptedSidecarWrite(
                id: jobID, folder: folder, capture: target.capture, intendedVersion: intended,
                writtenDraftValue: writtenDraftValue, fields: target.edit.writtenTemplateFields, batch: batch,
                embedding: target.interruptedEmbedding(failure, jobID: jobID, folder: folder)
            )
            state.withLock { state in
                state.interruptedSidecars[target.capture.id] = record
            }
            await hooks.onInterruptedSidecarRecorded?(record)
        }
    }

    private func settleResult(_ result: MetadataBatch.Result, embeddedSavedMetadata: Bool) {
        state.withLock { state in
            for outcome in result.outcomes {
                let hasFailed = !(state.failedWrites[outcome.id] ?? [:]).isEmpty
                guard outcome.status.needsAttention || hasFailed,
                      outcome.status != .unwritten || outcome.files.contains(where: { $0.outcome != .unattempted }) else { continue }
                let message = state.interruptedSidecars[outcome.id] == nil ? outcome.detail : InterruptedSidecarWrite.message
                recordWriteLocked(&state, fields: outcome.edit?.writtenTemplateFields ?? [], for: outcome.id,
                                  files: outcome.files, message: message, sidecarJob: outcome.sidecarJob,
                                  embeddedSavedMetadata: embeddedSavedMetadata)
                let issues = state.failedWrites[outcome.id] ?? [:]
                for (jobID, record) in state.pendingEmbeddings where record.captureID == outcome.id {
                    var retry = record
                    retry.remaining = record.remaining.filter { record.stillOwes($0, in: issues) }
                    state.pendingEmbeddings[jobID] = retry.remaining.isEmpty ? nil : retry
                }
            }
        }
    }

    private func recordWriteLocked(
        _ state: inout CoordinatorState, fields: Set<MetadataTemplateField>, for id: String,
        files: [(url: URL, outcome: OperationOutcome)], message: String?, sidecarJob: UUID?,
        embeddedSavedMetadata: Bool
    ) {
        guard !files.isEmpty else { return }
        var entry = state.failedWrites[id] ?? [:]
        for (file, outcome) in files {
            let sidecar = PhotoFile.Kind.from(extension: file.pathExtension) == .xmp
            switch outcome {
            case .verified:
                guard var issue = entry[file] else { continue }
                if sidecar { issue.publicationUncertain = false }
                issue.fields.subtract(fields)
                for field in fields { issue.sidecarEdits[field] = nil }
                if embeddedSavedMetadata { issue.needsSavedEmbedding = false }
                entry[file] = issue.fields.isEmpty && !issue.needsSavedEmbedding ? nil : issue
            case .failed, .uncertain, .unattempted:
                var issue = entry[file] ?? MetadataWriteIssue(message: "", publicationUncertain: false)
                if !issue.publicationUncertain {
                    if !sidecar || outcome != .uncertain || issue.message.isEmpty {
                        issue.message = outcome == .unattempted && sidecarJob != nil
                            ? "Embedding was not attempted." : (message ?? "Couldn’t save metadata.")
                    }
                    issue.publicationUncertain = outcome == .uncertain
                }
                issue.fields.formUnion(fields)
                if embeddedSavedMetadata && fields.isEmpty { issue.needsSavedEmbedding = true }
                for field in fields { issue.sidecarEdits[field] = sidecarJob }
                entry[file] = issue
            }
        }
        state.failedWrites[id] = entry.isEmpty ? nil : entry
    }
}
