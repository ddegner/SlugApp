import Foundation

/// A command is captured once, including both ends of each reviewed move.
public enum FolderRequest: Sendable {
    case transfer(ReviewFolderTransfer)
    case duplicate(URL, FolderScanRootIdentity)
    case rename(URL, URL, FolderScanRootIdentity)
    case trash(URL, FolderScanRootIdentity)
    case reverse(FolderJob.Receipt)

    public var intent: FolderJob.Item {
        switch self {
        case .transfer(let plan):
            .init(kind: plan.action == .move ? .move : .copy, source: plan.source, destination: plan.destination)
        case .duplicate(let url, _): .init(kind: .duplicate, source: url)
        case .rename(let url, let target, _): .init(kind: .rename, source: url, destination: target)
        case .trash(let url, _): .init(kind: .trash, source: url)
        case .reverse(.relocation(let plan)):
            .init(kind: plan.isRename ? .rename : .move, source: plan.destination, destination: plan.source)
        case .reverse(.location(let receipt)):
            if let trash = receipt.trash { .init(kind: .restore, source: trash, destination: receipt.original) }
            else { .init(kind: .trash, source: receipt.original) }
        }
    }
}

public struct FolderJob: Sendable {
    public enum Kind: String, Codable, Sendable { case copy, duplicate, move, rename, trash, restore }

    public enum Receipt: Codable, Sendable {
        case location(FolderLocationReceipt)
        case relocation(ReviewFolderTransfer)

        public var affectedFolders: [URL] {
            switch self {
            case .location(let receipt): [receipt.original]
            case .relocation(let plan): [plan.source, plan.destination]
            }
        }

        public var byteCount: Int {
            switch self {
            case .location(let receipt): receipt.byteCount
            case .relocation: 1_024
            }
        }

        func verified(forReversal: Bool) throws -> Self {
            switch self {
            case .location(let receipt):
                return .location(try receipt.validated(forReversal: forReversal))
            case .relocation(let plan):
                let original = try JobDirectory(url: plan.source.deletingLastPathComponent(), writable: false)
                let moved = try JobDirectory(url: plan.destination.deletingLastPathComponent(), writable: false)
                guard FolderScanRootIdentity.identity(at: original.url) == plan.sourceParentIdentity,
                      FolderScanRootIdentity.identity(at: moved.url) == plan.destinationParentIdentity,
                      try !original.contains(plan.source.lastPathComponent),
                      let folder = try moved.openSubfolderIfPresent(plan.destination.lastPathComponent, writable: false),
                      FolderScanRootIdentity.identity(at: folder.url) == plan.sourceIdentity else {
                    throw FileOperationError.unverified(plan.destination)
                }
                return self
            }
        }
    }

    public struct Item: Codable, Sendable {
        public let kind: Kind
        public let source: URL
        public internal(set) var destination: URL?
        public internal(set) var outcome: OperationOutcome = .unattempted
        public internal(set) var receipt: Receipt?
        public internal(set) var staging: URL?
        var stagingIdentity: FileIdentity?
        var problem: String?
        var stopped = false
    }

    public let id: UUID
    public internal(set) var items: [Item]
    public internal(set) var error: (any Error)?
    public var stopped: Bool { error is CancellationError || items.contains(where: \.stopped) }
    public var verified: [Item] { items.filter { $0.outcome == .verified } }
    public var problem: String? { error?.localizedDescription ?? items.lazy.compactMap(\.problem).first }
    public var complete: Bool { !stopped && problem == nil && items.allSatisfy { $0.outcome == .verified } }
    public var receipts: [Receipt] { verified.compactMap(\.receipt) }
    public var reversibleReceipts: [Receipt] {
        receipts.filter {
            if case .location(let receipt) = $0 { return receipt.supportsRestore != false }
            return true
        }
    }
    public var locations: [FolderLocationReceipt] {
        verified.compactMap { if case .location(let location) = $0.receipt { location } else { nil } }
    }

    fileprivate func checkCompletion() throws {
        if let error { throw error }
        guard complete else { throw FileOperationError.invalidRecipe }
    }
}

enum FolderCheckpoint { case prepared, published }

/// Write the proof before publication. Once the name changes, finish verification
/// even if Stop arrives. Only the next folder can be skipped at that point.
final class FolderPublication {
    typealias Probe = @Sendable (FolderJob.Item, FolderCheckpoint) throws -> Void
    var item: FolderJob.Item
    let journal: OperationJournal
    let job: UUID
    let index: Int
    let probe: Probe
    private(set) var published = false

    init(_ item: FolderJob.Item, journal: OperationJournal, job: UUID, index: Int, probe: @escaping Probe) {
        self.item = item
        self.journal = journal
        self.job = job
        self.index = index
        self.probe = probe
    }

    func save() throws {
        try journal.writeFolderItem(item, job: job, at: index)
    }

    func prepare(_ receipt: FolderJob.Receipt?) throws {
        item.receipt = receipt
        // After a crash this checkpoint alone cannot tell whether publication
        // started. The running worker still knows when Stop precedes the call.
        var checkpoint = item
        checkpoint.outcome = .uncertain
        try journal.writeFolderItem(checkpoint, job: job, at: index)
        try probe(item, .prepared)
        try Task.checkCancellation()
    }

    func finish(trash: FolderLocationReceipt? = nil, syncing directories: JobDirectory...) throws {
        published = true
        item.outcome = .uncertain
        // Finder chooses the Trash path. Never infer it from a filename on relaunch.
        if let trash {
            item.destination = trash.trash
            item.receipt = .location(trash)
            try save()
        }
        try probe(item, .published)
        for (index, directory) in directories.enumerated() where index == 0 || directory !== directories.first {
            try directory.sync()
        }
        // The exclusive rename or Finder's returned Trash URL completes publication.
        // Reopen the receipt only for interrupted work or a later Undo.
        item.outcome = .verified
        item.staging = nil
    }
}

extension FileOperations {
    public nonisolated static func supportsFolderUndo(at folder: URL) throws -> Bool {
        try JobDirectory(url: folder, writable: false).canPublish
    }

    public func performFolderJob(id: UUID, requests: [FolderRequest]) throws -> FolderJob {
        try performFolderJob(id: id, requests: requests) { _, _ in }
    }

    func performFolderJob(id: UUID, requests: [FolderRequest],
                          probe: @escaping FolderPublication.Probe) throws -> FolderJob {
        guard !requests.isEmpty else { throw FileOperationError.noFiles }
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        // Reject a changed Undo set before reversing even its first folder.
        let requests = try requests.map { request in
            guard case .reverse(let receipt) = request else { return request }
            return .reverse(try receipt.verified(forReversal: true))
        }
        var job = FolderJob(id: id, items: requests.map(\.intent))
        try journal.beginFolderJob(job)
        for (index, request) in requests.enumerated() {
            if Task.isCancelled { break }
            let write = FolderPublication(job.items[index], journal: journal, job: id, index: index, probe: probe)
            do {
                write.item.outcome = .failed
                try write.save()
                try applyFolderRequest(request, write: write)
            } catch {
                job.error = error
                write.item.stopped = error is CancellationError
                write.item.problem = error.localizedDescription
                if write.item.stopped && write.item.outcome == .failed {
                    write.item.outcome = .unattempted
                }
            }
            job.items[index] = write.item
            do { try write.save() }
            catch { job.error = error }
            if job.error != nil { break }
        }
        if job.error == nil, Task.isCancelled {
            // A Stop during the last publication is still a Stop, even when every folder verifies.
            let index = job.items.firstIndex { $0.outcome == .unattempted } ?? job.items.count - 1
            job.items[index].stopped = true
            job.error = CancellationError()
            do { try journal.writeFolderItem(job.items[index], job: id, at: index) }
            catch { job.error = error }
        }
        return job
    }

    public func finishFolderJob(_ id: UUID) throws {
        try journal.finishFolderJob(id)
    }

    public func pendingFolderPaths() throws -> Set<URL> {
        Set(try journal.pendingFolderJobs().flatMap(\.items).flatMap {
            [$0.source, $0.destination].compactMap { $0?.deletingLastPathComponent() }
        })
    }

    /// Inspection never repeats a mutation. A matching name alone proves nothing.
    public func recoverFolderJobs() throws -> [FolderJob] {
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        return try journal.pendingFolderJobs().map { job in
            var result = job
            for (index, item) in job.items.enumerated() {
                try Task.checkCancellation()
                guard item.outcome == .uncertain || item.outcome == .verified,
                      let receipt = item.receipt else { continue }
                if item.cleanUpStage() {
                    result.items[index].outcome = .failed
                    try journal.writeFolderItem(result.items[index], job: job.id, at: index)
                    continue
                }
                do {
                    _ = try receipt.verified(forReversal: false)
                    result.items[index].outcome = .verified
                } catch is CancellationError { throw CancellationError() }
                catch {
                    result.items[index].outcome = .uncertain
                    result.error = error
                }
            }
            return result
        }
    }
}

// Single-command callers share the same journal, validation and stop rules.
extension FileOperations {
    private func singleFolderChange(_ request: FolderRequest) throws -> FolderJob.Receipt {
        let job = try performFolderJob(id: UUID(), requests: [request])
        try job.checkCompletion()
        guard let receipt = job.receipts.first else { throw FileOperationError.unverified(request.intent.source) }
        try finishFolderJob(job.id)
        return receipt
    }

    private func changedLocation(_ request: FolderRequest) throws -> FolderLocationReceipt {
        guard case .location(let receipt) = try singleFolderChange(request) else { throw FileOperationError.invalidRecipe }
        return receipt
    }

    public func renameReviewFolder(_ source: URL, to destination: URL, identity: FolderScanRootIdentity) throws {
        _ = try singleFolderChange(.rename(source, destination, identity))
    }

    public func moveReviewFolder(_ plan: ReviewFolderTransfer) throws {
        guard plan.action == .move else { throw FileOperationError.invalidRecipe }
        _ = try singleFolderChange(.transfer(plan))
    }

    @discardableResult public func copyReviewFolder(_ plan: ReviewFolderTransfer) throws -> FolderLocationReceipt {
        guard plan.action == .copy else { throw FileOperationError.invalidRecipe }
        return try changedLocation(.transfer(plan))
    }

    public func duplicateReviewFolder(_ source: URL, identity: FolderScanRootIdentity) throws -> URL {
        try duplicateFolderReceipt(source, identity: identity).original
    }

    public func duplicateFolderReceipt(_ source: URL, identity: FolderScanRootIdentity) throws -> FolderLocationReceipt {
        try changedLocation(.duplicate(source, identity))
    }

    @discardableResult public func trashReviewFolder(
        _ source: URL, identity: FolderScanRootIdentity
    ) throws -> FolderLocationReceipt {
        try changedLocation(.trash(source, identity))
    }

    public func reverseFolderLocations(_ receipts: [FolderLocationReceipt],
                                       didMove: @Sendable (FolderLocationReceipt) -> Void) throws -> [FolderLocationReceipt] {
        let job = try performFolderJob(id: UUID(), requests: receipts.reversed().map { .reverse(.location($0)) })
        let locations = job.locations
        locations.forEach(didMove)
        try job.checkCompletion()
        try finishFolderJob(job.id)
        return locations
    }
}
