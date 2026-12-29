import Foundation
import SlugWire

/// One receipt per file command. Between groups it describes a stopped job.
/// Before touching a destination, persist the exact member or move at risk.
class ServerFileJob {
    let directory: Directory
    let journal: Journal
    var record: Receipt
    var progress: RemoteCopyProgress
    var removing: Bool { record.result.copy?.removed == true }

    init(job: UUID, directory: Directory, journal: Journal, kind: RemoteFileJobKind,
         destination: [String]? = nil, removing: Bool = false) {
        self.directory = directory
        self.journal = journal
        progress = RemoteCopyProgress(job: job, total: 0)
        record = Receipt(job: job, in: directory)
        record.result.copy = RemoteCopySummary(destination: destination ?? directory.path, removed: removing, kind: kind)
        if !kind.isFolder {
            record.result.targets = [:]
            if kind == .upload { record.uploads = [] } else { record.copies = [] }
            if kind.usesTrash && removing { record.trashedAt = Date() }
        }
    }

    func begin(_ prepare: () throws -> Void) throws -> RemoteReply {
        do {
            try prepare()
            record.result.stopped = progress.total > 0
        } catch {
            record.result.failures = [error.localizedDescription]
        }
        return try checkpoint()
    }

    func willPublish(_ path: String, key: String? = nil, move: CopiedGroup? = nil) throws {
        record.result.stopped = false
        record.result.complete = false
        record.result.uncertain = path
        record.pendingMove = move
        if let key { record.result.targets?[key]?.state = .uncertain }
        try journal.store(record)
    }

    func finishedGroup(_ key: String) throws -> RemoteReply {
        record.result.targets?[key]?.state = .saved
        progress.completed += 1
        record.result.stopped = progress.completed < progress.total
        return try checkpoint()
    }

    /// An unconfirmed publication must remain uncertain, even on failure.
    func failure(_ message: String, publishing: Bool, key: String? = nil, partial: Bool = false) throws -> RemoteReply {
        record.result.stopped = false
        record.result.failures = [message]
        if !publishing {
            record.pendingMove = nil
            record.result.uncertain = nil
            if let key { record.result.targets?[key]?.state = partial ? .partial : .failed }
        }
        return try checkpoint()
    }

    private func checkpoint() throws -> RemoteReply {
        record.result.complete = record.result.uncertain == nil
        try journal.store(record)
        return record.result.stopped == true ? .copyProgress(progress) : .result(record.result)
    }
}
