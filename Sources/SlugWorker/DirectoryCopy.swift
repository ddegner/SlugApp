import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// These proofs live only in the worker's private receipt. A client cannot name
/// a hidden file or ask for a rename by sending a path to Undo.
struct CopiedGroup: Codable {
    struct Member: Codable {
        let file: RemoteFile
        let parked: UUID?
        var proposedName: String?
        var originalRevision: String?
        var trashDirectoryID: String?
        var destinationName: String { proposedName ?? file.name }
    }

    let key: String
    let path: [String]
    let directoryID: String
    var members: [Member]
}

extension Directory {
    static func copyName(_ name: String, parked: UUID?) -> String {
        parked.map { ".slug-undo-" + $0.uuidString } ?? name
    }

    func copyFolder(_ path: [String]) throws -> Directory {
        try Directory(root: root, expected: rootID, path: path)
    }

    /// Destination browsing needs only folder names. Do not issue new photo IDs
    /// or build a second copy of a large Contact Sheet.
    func copyChildren() throws -> [String] {
        var current = stat()
        try check(fstat(fd, &current))
        var children: [String] = []
        try forEachEntry { name, entry in
            if entry.st_mode & S_IFMT == S_IFDIR && entry.st_dev == current.st_dev { children.append(name) }
        }
        try confirm()
        return children.sorted()
    }

    func makeFolder(_ path: [String]) throws -> Directory {
        guard path.starts(with: self.path), path.count <= 64, path.allSatisfy(SlugWire.isLeaf) else {
            throw RemoteError("Choose a folder within this share.")
        }
        try confirm()
        var folder = self
        for name in path.dropFirst(self.path.count) {
            if mkdirat(folder.fd, name, 0o755) == 0 {
                try check(fsync(folder.fd))
            } else if errno != EEXIST { try check(-1) }
            try folder.confirm()
            folder = try copyFolder(folder.path + [name])
        }
        return folder
    }

    /// Preflight every branch that converges on the same destination, even
    /// when the worker's filesystem folds case or normalizes Unicode.
    func checkCopies(_ groups: [CopiedGroup], removing: Bool, renaming: Bool = false, trashing: Bool = false) throws -> Membership {
        let start = try stamp()
        func stem(_ name: String) -> String { MediaFileKind.captureStem(name as NSString).lowercased() }
        var proposed = [String: [PlannedPhotoMember]]()
        var occupied = Set<String>()
        var outgoing = Set<String>()
        for (number, group) in groups.enumerated() {
            guard group.directoryID == dirID else { throw XMPStoreError.sourceChanged }
            for member in group.members {
                let name = member.destinationName
                guard let item = PlannedPhotoMember(name, group: number),
                      occupied.insert(name.lowercased()).inserted else {
                    throw RemoteError("More than one copy would be named \(name).")
                }
                proposed[stem(name), default: []].append(item)
                if renaming {
                    guard try info(member.file.name) == member.file else { throw XMPStoreError.sourceChanged }
                    outgoing.insert(member.file.name)
                    if let existing = try info(name), existing.revision != member.file.revision {
                        throw RemoteError("\(name) already exists.")
                    }
                    continue
                }
                if removing || member.parked != nil {
                    guard try storedMember(member) == member.file else {
                        throw RemoteError("\(name) changed since the copy.")
                    }
                }
                if removing { outgoing.insert(name) }
                else if try info(name) != nil { throw RemoteError("\(name) already exists.") }
            }
        }
        return try checkNeighbors(proposed, occupied: occupied, outgoing: outgoing, removing: removing,
                                  checkCatalogs: renaming || trashing, since: start)
    }

    /// Finder may also supply ordinary documents and unassigned sidecars.
    /// Include every leaf in collision checks and only known members in
    /// the same ownership checks as Copy on Server.
    func checkUpload(_ groups: [[String]], removing: Bool) throws -> Membership {
        let start = try stamp()
        var occupied = Set<String>()
        var proposed = [String: [PlannedPhotoMember]]()
        var outgoing = Set<String>()
        for (index, group) in groups.enumerated() {
            for name in group {
                guard SlugWire.isLeaf(name), name.rangeOfCharacter(from: .controlCharacters) == nil,
                      !name.contains(":") else { throw RemoteError("Choose a visible filename without control characters or colons.") }
                guard occupied.insert(name.lowercased()).inserted else {
                    throw RemoteError("More than one file would be named \(name).")
                }
                try FolderInventory.checkCatalog(name)
                if removing { outgoing.insert(name) }
                else {
                    var entry = stat()
                    if fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 { throw RemoteError("\(name) already exists.") }
                    if errno != ENOENT { try check(-1) }
                }
                if let item = PlannedPhotoMember(name, group: index) {
                    proposed[MediaFileKind.captureStem(name as NSString).lowercased(), default: []].append(item)
                }
            }
        }
        return try checkNeighbors(proposed, occupied: occupied, outgoing: outgoing, removing: removing,
                                  checkCatalogs: true, since: start)
    }

    private func checkNeighbors(_ proposed: [String: [PlannedPhotoMember]], occupied: Set<String>, outgoing: Set<String>,
                                removing: Bool, checkCatalogs: Bool, since start: Membership) throws -> Membership {
        var neighbors = [String: [PlannedPhotoMember]]()
        try forEachEntry { name, _ in
            if checkCatalogs { try FolderInventory.checkCatalog(name) }
            if outgoing.contains(name) { return }
            guard !occupied.contains(name.lowercased()) else { throw RemoteError("\(name) already exists.") }
            let key = MediaFileKind.captureStem(name as NSString).lowercased()
            guard proposed[key] != nil, let item = PlannedPhotoMember(name, group: -1) else { return }
            guard try info(name) != nil else {
                throw RemoteError("\(name) already exists.")
            }
            neighbors[key, default: []].append(item)
        }
        for (key, incoming) in proposed {
            guard PlannedPhotoMember.keepsSeparate(incoming, from: neighbors[key] ?? [], removing: removing) else {
                throw RemoteError("\(incoming[0].name) would change another photo’s files.")
            }
        }
        try confirm()
        guard try stamp() == start else { throw XMPStoreError.sourceChanged }
        return start
    }

    /// Shared by photo copies and complete folder duplicates. Verify
    /// each block from the staged file before it can become visible.
    static func copyBytes(_ input: FileHandle, to output: FileHandle, count: Int64) throws {
        var offset: Int64 = 0
        while offset < count {
            let length = Int(min(1 << 20, count - offset))
            guard let data = try input.read(upToCount: length), data.count == length else {
                throw XMPStoreError.sourceChanged
            }
            try output.write(contentsOf: data)
            try output.seek(toOffset: UInt64(offset))
            guard try output.read(upToCount: length) == data else { throw RemoteError("Copy verification failed.") }
            offset += Int64(length)
        }
        guard slug_copy_attributes(output.fileDescriptor, input.fileDescriptor) == 0 else {
            throw RemoteError("Could not preserve file attributes.")
        }
        try output.synchronize()
    }

    /// Stream and verify one file inside the archive. The original never
    /// passes through the wire, even for a RAW larger than the reply limit.
    func copyFile(_ member: RemoteFile, from source: Directory, named name: String,
                  publishing: inout Bool) throws -> CopiedGroup.Member {
        let input = try source.openFile(member)
        let stage = ".slug-copy-" + UUID().uuidString
        let out = openat(fd, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try check(out)
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        defer {
            var opened = stat(), current = stat()
            if fstat(out, &opened) == 0, fstatat(fd, stage, &current, AT_SYMLINK_NOFOLLOW) == 0,
               identity(opened) == identity(current) { unlinkat(fd, stage, 0) }
            try? output.close()
        }
        let started = try stamp()
        try Self.copyBytes(input, to: output, count: member.bytes)
        try source.confirm()
        try confirm()
        var staged = stat(), stored = stat()
        try check(fstat(out, &staged))
        try check(fstatat(fd, stage, &stored, AT_SYMLINK_NOFOLLOW))
        guard try source.info(member.name) == member, try stamp() == started,
              identity(staged) == identity(stored), staged.st_size == member.bytes,
              staged.st_nlink == 1 else { throw XMPStoreError.sourceChanged }
        try check(slug_exchange(fd, stage, name, 0))
        publishing = true
        try check(fsync(fd))
        try confirm()
        guard let file = try info(name), file.revision.hasPrefix(identity(staged) + ":"),
              file.bytes == member.bytes else { throw XMPStoreError.sourceChanged }
        return .init(file: file, parked: nil)
    }

    func reverseCopy(_ member: CopiedGroup.Member, removing: Bool,
                     publishing: inout Bool) throws -> CopiedGroup.Member {
        let name = member.file.name
        let parked = removing ? UUID() : nil
        let from = Self.copyName(name, parked: member.parked)
        let to = Self.copyName(name, parked: parked)
        try confirm()
        guard removing == (member.parked == nil), try info(name, parked: member.parked) == member.file else {
            throw XMPStoreError.sourceChanged
        }
        try check(slug_exchange(fd, from, to, 0))
        publishing = true
        try check(fsync(fd))
        try confirm()
        guard let file = try info(name, parked: parked),
              file.matchesMovedFile(member.file) else {
            // The name changed at the publication boundary. Never overwrite a
            // second arrival, even while trying to put the first one back.
            if slug_exchange(fd, to, from, 0) == 0 { try check(fsync(fd)) }
            throw XMPStoreError.sourceChanged
        }
        return .init(file: file, parked: parked, originalRevision: member.file.revision)
    }
}
