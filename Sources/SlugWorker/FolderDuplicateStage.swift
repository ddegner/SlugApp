import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A complete sibling directory becomes visible in a single exclusive rename.
/// A stopped or disconnected copy can remove only entries it created and
/// still recognizes in its private staging folder.
final class FolderDuplicateStage {
    let location: FolderParent
    let root: FolderNode
    private(set) var inventory = FolderInventory()
    private var published = false

    init(in parent: Directory, job: UUID) throws {
        let slot = FolderSlot(parent: parent, name: ".slug-folder-" + job.uuidString)
        location = try FolderParent(parent, at: slot)
        try parent.confirm()
        try check(mkdirat(parent.fd, slot.name, 0o700))
        root = try location.openRoot()
    }

    func makeDirectories(_ snapshot: FolderInventory) throws {
        for key in snapshot.directories.keys.sorted() {
            let path = key.split(separator: "/").map(String.init)
            guard let name = path.last else { throw XMPStoreError.sourceChanged }
            let parent = try root.descend(path.dropLast(), directories: inventory.directories)
            try check(mkdirat(parent.fd, name, 0o700))
            let folder = try FolderNode(in: parent.fd, volume: parent.volume, name: name)
            inventory.directories[key] = folder.id
            try check(fsync(parent.fd))
        }
    }

    func copy(_ file: FolderInventory.File, from source: FolderNode, snapshot: FolderInventory) throws {
        let enclosing = file.path.dropLast()
        let parent = try source.descend(enclosing, directories: snapshot.directories)
        try parent.confirm(file)
        let fd = openat(parent.fd, file.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        try check(fd)
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var before = stat()
        try check(fstat(fd, &before))
        guard parent.volume.fileRevision(before) == file.revision else { throw XMPStoreError.sourceChanged }
        let destination = try root.descend(enclosing, directories: inventory.directories)
        let out = openat(destination.fd, file.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try check(out)
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        var current = stat(), created = stat()
        try check(fstat(out, &created))
        var complete = false
        defer {
            if !complete, fstatat(destination.fd, file.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_dev == created.st_dev, current.st_ino == created.st_ino {
                unlinkat(destination.fd, file.name, 0)
            }
        }
        try Directory.copyBytes(input, to: output, count: file.bytes)
        try check(fstat(out, &current))
        guard current.st_nlink == 1, current.st_size == file.bytes else { throw XMPStoreError.sourceChanged }
        let installed = FolderInventory.File(path: file.path, name: file.name, revision: destination.volume.fileRevision(current), bytes: file.bytes)
        try parent.confirm(file)
        try destination.confirm(installed)
        try check(fsync(destination.fd))
        inventory.files.append(installed)
        complete = true
    }

    func publish(to target: FolderParent) throws {
        try target.confirm()
        guard try location.identityAtName() == root.id else { throw XMPStoreError.sourceChanged }
        try check(fsync(root.fd))
        try check(slug_relocate(location.fd, location.slot.name, target.fd, target.slot.name))
        published = true
    }

    deinit {
        guard !published, (try? location.identityAtName()) == root.id else { return }
        for file in inventory.files {
            guard let folder = try? root.descend(file.path.dropLast(), directories: inventory.directories),
                  (try? folder.confirm(file)) != nil else { continue }
            unlinkat(folder.fd, file.name, 0)
        }
        for key in inventory.directories.keys.sorted().reversed() {
            let path = key.split(separator: "/").map(String.init)
            guard let name = path.last, let parent = try? root.descend(path.dropLast(), directories: inventory.directories),
                  let node = try? FolderNode(in: parent.fd, volume: parent.volume, name: name), node.id == inventory.directories[key] else { continue }
            unlinkat(parent.fd, name, AT_REMOVEDIR)
        }
        if (try? location.identityAtName()) == root.id {
            unlinkat(location.fd, location.slot.name, AT_REMOVEDIR)
            fsync(location.fd)
        }
    }
}
