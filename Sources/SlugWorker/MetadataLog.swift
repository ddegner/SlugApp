import Foundation
import Dispatch
import Synchronization
import SlugWire
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A multi-photo save records the plan once. Each publication has a durable
/// intent and a verified result. Only a settled job needs a full JSON snapshot.
final class MetadataLog {
    private let output: FileHandle
    private let encoder = JSONEncoder()
    private let name: String

    private enum Step: Codable {
        case start(Receipt)
        case intent(Reversal, path: String, owner: String?)
        case verified(id: String, photo: RemotePhoto, target: RemoteTarget, restored: String?, boundary: Bool)
    }

    init(_ receipt: Receipt, directory: Int32) throws {
        name = receipt.result.job.uuidString + ".progress"
        let fd = openat(directory, name, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try check(fd)
        output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try append(.start(receipt))
        try check(fsync(directory))
    }

    private func append(_ step: Step, alongside other: FileHandle? = nil) throws {
        var data = try encoder.encode(step)
        data.append(10)
        try output.write(contentsOf: data)
        // No publication depends on an unchanged row. The next intent or the
        // final receipt covers it. A progress reply always needs its own proof.
        if case .verified(_, _, let target, _, false) = step, target.state == .unchanged { return }
        try Self.sync(output, alongside: other)
    }

    /// Only the two independent waits for this one file may overlap. Join
    /// both, even on failure, before exchanging names or starting more work.
    static func sync(_ log: FileHandle, alongside other: FileHandle?) throws {
        guard let other else { return try check(fsync(log.fileDescriptor)) }
        let failure = Mutex<POSIXErrorCode?>(nil)
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if fsync(index == 0 ? log.fileDescriptor : other.fileDescriptor) != 0 {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                failure.withLock { $0 = code }
            }
        }
        if let code = failure.withLock({ $0 }) { throw POSIXError(code) }
    }

    func intent(_ edit: Reversal, path: String, owner: String?, staged: FileHandle? = nil) throws {
        try append(.intent(edit, path: path, owner: owner), alongside: staged)
    }

    func verified(_ photo: RemotePhoto, id: String, target: RemoteTarget, restored: String?, boundary: Bool) throws {
        try append(.verified(id: id, photo: photo, target: target, restored: restored, boundary: boundary))
    }

    func retire(in directory: Int32) {
        // Never remove the only evidence. The settled JSON is already synced.
        try? output.close()
        unlinkat(directory, name, 0)
    }

    /// A torn final line has not been acknowledged. The preceding intent
    /// remains uncertain until the photographer checks the files.
    static func recover(_ data: Data) throws -> Receipt {
        var lines = data[...]
        let decoder = JSONDecoder()
        func next() throws -> Step? {
            guard let end = lines.firstIndex(of: 10) else { return nil }
            let step = try decoder.decode(Step.self, from: lines[..<end])
            lines = lines[lines.index(after: end)...]
            return step
        }
        let invalid = RemoteError("Invalid metadata save record.")
        guard case .start(var record) = try next() else { throw invalid }
        while let step = try next() {
            switch step {
            case .start: throw invalid
            case .intent(let change, let path, let owner):
                guard record.pending == nil, record.result.targets?[change.photo] != nil else { throw invalid }
                record.pending = change
                record.result.targets?[change.photo]?.state = .uncertain
                record.result.uncertain = path
                record.result.complete = false
                record.result.stopped = false
                if let owner {
                    if record.nestedOwners == nil { record.nestedOwners = [:] }
                    record.nestedOwners?[change.photo] = owner
                }
            case .verified(let id, let photo, let target, let restored, let boundary):
                guard record.result.targets?[id] != nil else { throw invalid }
                if let change = record.pending, let path = record.result.uncertain {
                    guard change.photo == id else { throw invalid }
                    if let restored, let file = photo.files.first(where: { $0.name == change.name }) {
                        record.restored(restored, to: file.revision)
                    }
                    record.changes.append(change)
                    record.result.saved.append(path)
                } else if target.state != .unchanged { throw invalid }
                record.pending = nil
                record.result.uncertain = nil
                record.result.photos[id] = photo
                record.result.targets?[id] = target
                record.result.complete = boundary
                record.result.stopped = boundary
            }
        }
        return record
    }
}

extension Journal {
    func startMetadata(_ receipt: Receipt) throws -> MetadataLog? {
        guard writable else { throw RemoteError("This session is read-only.") }
        guard (receipt.result.targets?.count ?? 0) > 1 else {
            try store(receipt)
            return nil
        }
        return try MetadataLog(receipt, directory: handle.fileDescriptor)
    }

    func finishMetadata(_ receipt: Receipt, log: MetadataLog?) throws {
        try store(receipt)
        log?.retire(in: handle.fileDescriptor)
    }
}
