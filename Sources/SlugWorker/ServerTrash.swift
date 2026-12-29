import Foundation
import FrameReviewMetadata
import SlugWire
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The worker has authority over one pinned archive, not the desktop Trash
/// of the Mac that happens to be viewing it. Keep names and bytes intact on
/// the original volume. A server operator can also recover the files by name.
struct TrashDirectory {
    let handle: FileHandle
    let id: String
    var fd: Int32 { handle.fileDescriptor }

    init(parent: Directory, job: UUID, create: Bool) throws {
        let name = ".slug-trash-" + job.uuidString
        try parent.confirm()
        if create {
            try check(mkdirat(parent.fd, name, 0o700))
            try check(fsync(parent.fd))
        }
        let descriptor = openat(parent.fd, name, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        try check(descriptor)
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var folder = stat(), owner = stat()
        try check(fstat(descriptor, &folder))
        try check(fstat(parent.fd, &owner))
        guard folder.st_dev == owner.st_dev, folder.st_uid == geteuid(), folder.st_mode & 0o077 == 0 else {
            throw RemoteError("Server Trash must be private and on the same volume.")
        }
        id = identity(folder)
    }
}

extension Directory {
    func storedMember(_ member: CopiedGroup.Member) throws -> RemoteFile? {
        if let id = member.trashDirectoryID {
            guard let job = member.parked else { throw XMPStoreError.sourceChanged }
            let directory = try TrashDirectory(parent: self, job: job, create: false)
            guard directory.id == id else { throw XMPStoreError.sourceChanged }
            return try Self.info(member.file.name, in: directory.fd)
        }
        return try info(member.file.name, parked: member.parked)
    }

    /// Create once per owning folder. Never accept a directory somebody
    /// already placed at the proposed name, or a replacement between steps.
    func makeTrash(_ job: UUID) throws -> String {
        try TrashDirectory(parent: self, job: job, create: true).id
    }

    func moveToOrFromTrash(_ group: CopiedGroup, trash: UUID, directoryID: String,
                           removing: Bool, publishing: inout Bool) throws -> CopiedGroup {
        let storage = try TrashDirectory(parent: self, job: trash, create: false)
        guard storage.id == directoryID else { throw XMPStoreError.sourceChanged }
        let from = removing ? fd : storage.fd
        let to = removing ? storage.fd : fd
        var saved = CopiedGroup(key: group.key, path: group.path, directoryID: dirID, members: [])
        do {
            for member in group.members {
                let name = member.file.name
                try confirm()
                guard try TrashDirectory(parent: self, job: trash, create: false).id == directoryID,
                      try Self.info(name, in: from) == member.file else { throw XMPStoreError.sourceChanged }
                try check(slug_relocate(from, name, to, name))
                publishing = true
                guard let moved = try Self.info(name, in: to), moved.matchesMovedFile(member.file) else {
                    throw XMPStoreError.sourceChanged
                }
                saved.members.append(.init(file: moved, parked: removing ? trash : nil,
                                           originalRevision: member.file.revision, trashDirectoryID: removing ? directoryID : nil))
                publishing = false
            }
            try check(fsync(from))
            try check(fsync(to))
            try confirm()
            guard try TrashDirectory(parent: self, job: trash, create: false).id == directoryID else {
                throw XMPStoreError.sourceChanged
            }
            for member in saved.members {
                guard try Self.info(member.file.name, in: to) == member.file else { throw XMPStoreError.sourceChanged }
            }
            return saved
        } catch {
            for moved in saved.members.reversed() {
                let name = moved.file.name
                guard (try? Self.info(name, in: to)) == moved.file, slug_relocate(to, name, from, name) == 0 else {
                    publishing = true
                    continue
                }
            }
            if fsync(from) != 0 || fsync(to) != 0 { publishing = true }
            throw error
        }
    }
}

extension Journal {
    /// Only removal receipts have the .trash extension. A restored group
    /// leaves its original private directory empty and drops out of this list.
    func trashBatches(in root: Directory, includeFolders: Bool, excluding publishing: UUID?) throws -> [RemoteTrashBatch] {
        try root.confirm()
        let fd = openat(handle.fileDescriptor, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        try check(fd)
        guard let stream = fdopendir(fd) else { close(fd); throw RemoteError("Cannot read Server Trash.") }
        defer { closedir(stream) }
        var batches = [RemoteTrashBatch]()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { try check(-1) }
                break
            }
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { bytes in
                String(validatingCString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }), name.hasSuffix(".trash"), let job = UUID(uuidString: String(name.dropLast(6))),
                  job != publishing, let receipt = try lookup(job), let date = receipt.trashedAt,
                  receipt.rootID == root.rootID, receipt.result.copy?.removed == true else { continue }
            if receipt.result.copy?.kind.isFolder == true {
                if includeFolders, let batch = folderBatch(receipt, in: root, date: date) { batches.append(batch) }
                continue
            }
            guard receipt.result.copy?.kind.usesTrash == true else { continue }
            var groups = receipt.groupsForRestore(in: root)
            guard !groups.isEmpty || receipt.folderID == root.dirID else { continue }
            var problem: String?
            if !receipt.result.complete || receipt.result.uncertain != nil {
                problem = "The move was interrupted. Check the original folder and its private Trash folder on the server."
                if let pending = receipt.pendingMove { groups.append(pending) }
            } else {
                do {
                    groups = try remainingTrash(groups, in: root)
                } catch {
                    problem = "Files in this batch changed or cannot be checked. Inspect them on the server."
                }
            }
            guard !groups.isEmpty else { continue }
            let examples = groups.prefix(3).compactMap { receipt.result.targets?[$0.key]?.name }
            batches.append(RemoteTrashBatch(id: job, date: date, count: groups.count,
                                             files: groups.reduce(0) { $0 + $1.members.count },
                                             examples: examples, problem: problem))
        }
        return batches.sorted { $0.date > $1.date }
    }

    private func folderBatch(_ receipt: Receipt, in root: Directory, date: Date) -> RemoteTrashBatch? {
        guard let effect = receipt.result.folder, let path = effect.source, let name = path.last,
              receipt.folderProof?.current.parentID == root.dirID ||
              (receipt.folderProof == nil && Array(path.dropLast()) == root.path) else { return nil }
        var problem: String?
        do {
            guard receipt.result.complete, let proof = receipt.folderProof, proof.current.parked != nil,
                  proof.current.parentID == root.dirID else {
                if receipt.result.complete { return nil }
                throw XMPStoreError.sourceChanged
            }
            let source = try proof.current.inSameParent(root).resolve(in: root)
            guard try source.identityAtName() != nil else { return nil }
            let folder = try source.openRoot(expected: proof.id)
            try FolderInventory(folder, depth: path.count).verify(proof.inventory, journal: self)
        } catch {
            problem = "Check this folder and its contents on the server before restoring."
        }
        return RemoteTrashBatch(id: receipt.result.job, date: date, count: 1, files: effect.files,
                                examples: [name], problem: problem, isFolder: true)
    }

    /// After a stopped restore a batch may contain fewer whole photos.
    /// Never turn a partially missing photo into a smaller capture.
    func remainingTrash(_ groups: [CopiedGroup], in root: Directory) throws -> [CopiedGroup] {
        try groups.filter { group in
            let folder = try root.copyFolder(group.path)
            guard folder.dirID == group.directoryID else { throw XMPStoreError.sourceChanged }
            let present = try group.members.compactMap { try folder.storedMember($0) }
            if present.isEmpty { return false }
            guard present == group.members.map(\.file) else { throw XMPStoreError.sourceChanged }
            return true
        }
    }
}

extension Receipt {
    /// A folder change carries its private storage with it. Never use a
    /// matching pathname alone to reclaim a batch left at another location.
    func groupsForRestore(in root: Directory) -> [CopiedGroup] {
        guard rootID == root.rootID else { return [] }
        return (copies ?? []).compactMap { group in
            var owner: [String]
            if group.directoryID == root.dirID {
                owner = root.path
            } else if folderID == root.dirID, group.path.starts(with: path) {
                owner = root.path + group.path.dropFirst(path.count)
            } else { return nil }
            return CopiedGroup(key: group.key, path: owner, directoryID: group.directoryID, members: group.members)
        }
    }
}
