import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A drop can contain files that will never be a RemotePhoto. Keep their
/// identities in the worker receipt without inventing a media type.
struct UploadedGroup: Codable {
    struct Member: Codable {
        let name: String
        let revision: String
        let parked: UUID?
        var leaf: String { Directory.copyName(name, parked: parked) }

        func verified(in folder: Directory, journal: Journal) throws -> Self {
            var info = stat()
            try check(fstatat(folder.fd, leaf, &info, AT_SYMLINK_NOFOLLOW))
            let current = fileRevision(info)
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  journal.recognizes(revision, as: current) else {
                throw RemoteError("\(name) changed since the upload.")
            }
            return Self(name: name, revision: current, parked: parked)
        }

        func install(in folder: Directory, removing: Bool, publishing: inout Bool) throws -> Self {
            guard removing == (parked == nil) else { throw XMPStoreError.sourceChanged }
            let next = removing ? UUID() : nil
            let target = Directory.copyName(name, parked: next)
            try check(slug_exchange(folder.fd, leaf, target, 0))
            publishing = true
            try check(fsync(folder.fd))
            try folder.confirm()
            var checked = stat()
            try check(fstatat(folder.fd, target, &checked, AT_SYMLINK_NOFOLLOW))
            let after = fileRevision(checked)
            guard checked.st_nlink == 1, sameMovedFile(after, revision) else { throw XMPStoreError.sourceChanged }
            return Self(name: name, revision: after, parked: next)
        }
    }

    let key: String
    let folderID: String
    var members: [Member]
}

/// One private file per member of the current group. Only the member
/// currently receiving bytes needs an open file descriptor.
private final class UploadStage {
    let folder: Directory
    let file: RemoteUploadFile
    let token = UUID()
    private let id: String
    private var output: FileHandle?
    private var offset: Int64 = 0
    private(set) var proof: UploadedGroup.Member?

    init(_ file: RemoteUploadFile, in folder: Directory) throws {
        self.folder = folder
        self.file = file
        let name = Directory.copyName(file.name, parked: token)
        let fd = openat(folder.fd, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        try check(fd)
        output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var opened = stat()
        try check(fstat(fd, &opened))
        id = identity(opened)
    }

    func append(_ bytes: Data, at position: Int64, checksum: String) throws {
        guard let output, offset == position, bytes.count <= SlugWire.chunk,
              !bytes.isEmpty || file.bytes == 0, Int64(bytes.count) <= file.bytes - offset else {
            throw RemoteError("Unexpected upload position or length for \(file.name).")
        }
        try output.write(contentsOf: bytes)
        try output.seek(toOffset: UInt64(offset))
        let stored = bytes.isEmpty ? Data() : try output.read(upToCount: bytes.count)
        guard let stored, stored == bytes, try digest(stored) == checksum else {
            throw RemoteError("Could not verify the uploaded bytes for \(file.name).")
        }
        offset += Int64(bytes.count)
        guard offset == file.bytes else { return }
        let (seconds, remainder) = file.modifiedNanoseconds.quotientAndRemainder(dividingBy: 1_000_000_000)
        let time = timespec(tv_sec: Int(seconds) - (remainder < 0 ? 1 : 0),
                            tv_nsec: Int(remainder < 0 ? remainder + 1_000_000_000 : remainder))
        try check(futimens(output.fileDescriptor, [time, time]))
        try output.synchronize()
        var done = stat()
        try check(fstat(output.fileDescriptor, &done))
        guard identity(done) == id, done.st_nlink == 1, done.st_size == file.bytes else {
            throw XMPStoreError.sourceChanged
        }
        proof = UploadedGroup.Member(name: file.name, revision: fileRevision(done), parked: token)
        try output.close()
        self.output = nil
    }

    deinit {
        let leaf = Directory.copyName(file.name, parked: token)
        var current = stat()
        if fstatat(folder.fd, leaf, &current, AT_SYMLINK_NOFOLLOW) == 0,
           identity(current) == id, current.st_nlink == 1,
           proof == nil || proof?.revision == fileRevision(current) {
            unlinkat(folder.fd, leaf, 0)
        }
    }
}

/// Acknowledging a block never publishes anything. The Mac verifies the
/// original through its last read before asking to publish a whole group.
final class ServerUploadJob {
    let path: [String]
    private let root: Directory
    private let journal: Journal
    private let removing: Bool
    private var destination: Directory?
    private var record: Receipt
    private var recipe = [[RemoteUploadFile]]()
    private var reversing = [UploadedGroup]()
    private var stages = [UploadStage]()
    private var inspected: Directory.Membership?
    private(set) var progress: RemoteCopyProgress

    init(job: UUID, directory: Directory, journal: Journal, destination: [String], removing: Bool = false) {
        root = directory
        self.journal = journal
        path = destination
        self.removing = removing
        progress = RemoteCopyProgress(job: job, total: 0)
        record = Receipt(rootID: directory.rootID, folderID: directory.dirID, path: directory.path,
                         result: RemoteResult(job: job), uploads: [])
        record.result.targets = [:]
        record.result.copy = RemoteCopySummary(destination: destination, removed: removing, kind: .upload)
    }

    private var key: String {
        reversing.isEmpty ? String(progress.completed) : reversing[progress.completed].key
    }

    private func remainingNames() -> [[String]] {
        if !reversing.isEmpty { return reversing.dropFirst(progress.completed).map { $0.members.map(\.name) } }
        return recipe.dropFirst(progress.completed).map { $0.map(\.name) }
    }

    func begin(_ groups: [[RemoteUploadFile]], issued: IssuedFolders) throws -> RemoteReply {
        try prepare {
            guard (1...2000).contains(groups.count), groups.allSatisfy({ (1...64).contains($0.count) }),
                  groups.allSatisfy({ $0.allSatisfy { $0.bytes >= 0 } }) else {
                throw RemoteError("Drop up to 2,000 photos or files at a time.")
            }
            guard let id = issued.identity(at: path) else { throw RemoteError("Choose a listed folder.") }
            recipe = groups
            for (index, group) in groups.enumerated() {
                record.result.targets?[String(index)] = RemoteTarget(group[0].name)
            }
            return id
        }
    }

    func reverse(_ original: Receipt) throws -> RemoteReply {
        try prepare {
            guard original.result.complete, original.result.uncertain == nil, let groups = original.uploads,
                  let first = groups.first, groups.allSatisfy({ !$0.members.isEmpty && $0.folderID == first.folderID })
            else { throw RemoteError("No verified uploads to undo.") }
            reversing = groups.reversed()
            for group in reversing { record.result.targets?[group.key] = RemoteTarget(group.members[0].name) }
            return first.folderID
        }
    }

    private func prepare(_ plan: () throws -> String) throws -> RemoteReply {
        do {
            let id = try plan()
            let folder = try root.copyFolder(path)
            guard folder.dirID == id else { throw RemoteError("The destination folder changed. Open it again.") }
            destination = folder
            let names = remainingNames()
            inspected = try folder.checkUpload(names, removing: removing)
            for group in reversing {
                for member in group.members { _ = try member.verified(in: folder, journal: journal) }
            }
            progress = RemoteCopyProgress(job: progress.job, total: names.count)
            record.result.stopped = true
        } catch {
            record.result.failures = [error.localizedDescription]
        }
        record.result.complete = true
        try journal.store(record)
        return record.result.failures.isEmpty ? .copyProgress(progress) : .result(record.result)
    }

    private func checkDestination(_ folder: Directory) throws {
        try folder.confirm()
        if try folder.stamp() != inspected {
            inspected = try folder.checkUpload(remainingNames(), removing: removing)
        }
    }

    func receive(member: Int, offset: Int64, data: Data, checksum: String) throws -> RemoteReply {
        do {
            guard let folder = destination, reversing.isEmpty,
                  recipe[progress.completed].indices.contains(member) else {
                throw RemoteError("Unexpected upload member.")
            }
            if member == stages.count, stages.last == nil || stages.last?.proof != nil {
                try checkDestination(folder)
                stages.append(try UploadStage(recipe[progress.completed][member], in: folder))
                inspected = try folder.stamp()
            }
            guard stages.indices.last == member, let stage = stages.last else {
                throw RemoteError("Unexpected upload order.")
            }
            try stage.append(data, at: offset, checksum: checksum)
            return .ok
        } catch {
            return try failure(error, key: key, publishing: false, partial: false)
        }
    }

    private func failure(_ error: Error, key: String, publishing: Bool, partial: Bool) throws -> RemoteReply {
        record.result.stopped = false
        record.result.failures = [error.localizedDescription]
        if !publishing {
            record.result.uncertain = nil
            record.result.targets?[key]?.state = partial ? .partial : .failed
        }
        record.result.complete = !publishing
        try journal.store(record)
        return .result(record.result)
    }

    func advance(stop: Bool) throws -> RemoteReply {
        if stop { return .result(record.result) }
        let key = self.key
        var publishing = false
        var count = 0
        do {
            guard let folder = destination else { throw XMPStoreError.sourceChanged }
            try checkDestination(folder)
            let members: [UploadedGroup.Member]
            if reversing.isEmpty {
                members = stages.compactMap(\.proof)
                guard members.count == recipe[progress.completed].count else {
                    throw RemoteError("The upload is incomplete.")
                }
            } else { members = reversing[progress.completed].members }
            let verified = try members.map { try $0.verified(in: folder, journal: journal) }
            var saved = UploadedGroup(key: key, folderID: folder.dirID, members: [])
            record.result.stopped = false
            for member in verified {
                let location = (path + [member.name]).joined(separator: "/")
                record.result.targets?[key]?.state = .uncertain
                record.result.uncertain = location
                record.result.complete = false
                try journal.store(record)
                try folder.confirm()
                guard try folder.stamp() == inspected else { throw XMPStoreError.sourceChanged }
                let current = try member.verified(in: folder, journal: journal)
                let installed = try current.install(in: folder, removing: removing, publishing: &publishing)
                saved.members.append(installed)
                if count == 0 { record.uploads?.append(saved) }
                else { record.uploads?[progress.completed] = saved }
                count += 1
                record.result.saved.append(location)
                record.result.uncertain = nil
                publishing = false
                inspected = try folder.stamp()
            }
            stages.removeAll()
            record.result.targets?[key]?.state = .saved
            progress.completed += 1
            record.result.stopped = progress.completed < progress.total
            record.result.complete = true
        } catch {
            return try failure(error, key: key, publishing: publishing, partial: count > 0)
        }
        try journal.store(record)
        return record.result.stopped == true ? .copyProgress(progress) : .result(record.result)
    }
}
