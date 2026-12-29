import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A folder receipt contains two checked parents and a complete inventory.
struct FolderSlot: Codable {
    let parent: [String]
    let parentID: String
    let name: String
    var parked: UUID?
    var storageID: String?

    var visible: [String]? { parked == nil ? parent + [name] : nil }

    init(parent: Directory, name: String) {
        self.parent = parent.path
        parentID = parent.dirID
        self.name = name
    }

    func inSameParent(_ folder: Directory) throws -> FolderSlot {
        guard folder.dirID == parentID else { throw XMPStoreError.sourceChanged }
        var updated = FolderSlot(parent: folder, name: name)
        updated.parked = parked
        updated.storageID = storageID
        return updated
    }

    func resolve(in root: Directory) throws -> FolderParent {
        let directory = try root.copyFolder(parent)
        guard directory.dirID == parentID else { throw XMPStoreError.sourceChanged }
        return try FolderParent(directory, at: self)
    }

    static func parking(_ name: String, under parent: Directory, job: UUID) throws -> Self {
        var slot = Self(parent: parent, name: name)
        slot.parked = job
        slot.storageID = try parent.makeTrash(job)
        return slot
    }
}

struct FolderParent {
    let directory: Directory
    let slot: FolderSlot
    private let trash: TrashDirectory?
    var fd: Int32 { trash?.fd ?? directory.fd }

    init(_ directory: Directory, at slot: FolderSlot) throws {
        self.slot = slot
        self.directory = directory
        trash = try slot.parked.map { try TrashDirectory(parent: directory, job: $0, create: false) }
        guard directory.dirID == slot.parentID, trash?.id == slot.storageID else { throw XMPStoreError.sourceChanged }
    }

    func confirm() throws {
        try directory.confirm()
        if let job = slot.parked {
            guard try TrashDirectory(parent: directory, job: job, create: false).id == slot.storageID else {
                throw XMPStoreError.sourceChanged
            }
        }
    }

    func identityAtName() throws -> String? {
        try confirm()
        var item = stat()
        if fstatat(fd, slot.name, &item, AT_SYMLINK_NOFOLLOW) == 0 { return directory.volume.identity(item) }
        if errno == ENOENT { return nil }
        try check(-1)
        return nil
    }

    func openRoot(expected: String? = nil) throws -> FolderNode {
        try confirm()
        return try FolderNode(in: fd, volume: directory.volume, name: slot.name, expected: expected)
    }
}

struct FolderNode {
    let handle: FileHandle
    let id: String
    let volume: ServerVolume
    var fd: Int32 { handle.fileDescriptor }

    init(in parent: Int32, volume: ServerVolume, name: String, expected: String? = nil) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw RemoteError("Invalid folder name.")
        }
        let descriptor = openat(parent, name, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        try check(descriptor)
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var item = stat(), owner = stat()
        try check(fstat(descriptor, &item))
        try check(fstat(parent, &owner))
        self.volume = volume
        id = volume.identity(item)
        guard item.st_dev == owner.st_dev, expected == nil || expected == id else { throw XMPStoreError.sourceChanged }
    }

    func descend(_ path: ArraySlice<String>, directories: [String: String]) throws -> FolderNode {
        var node = self
        var key = ""
        for name in path {
            key += name + "/"
            guard let id = directories[key] else { throw XMPStoreError.sourceChanged }
            node = try FolderNode(in: node.fd, volume: volume, name: name, expected: id)
        }
        return node
    }

    func confirm(_ entry: FolderInventory.File) throws {
        var item = stat()
        try check(fstatat(fd, entry.name, &item, AT_SYMLINK_NOFOLLOW))
        guard item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1,
              volume.fileRevision(item) == entry.revision else { throw XMPStoreError.sourceChanged }
    }
}

struct FolderInventory: Codable, Equatable {
    struct File: Codable, Equatable {
        let path: [String]
        let name: String
        let revision: String
        let bytes: Int64
    }

    var directories = [String: String]()
    var files = [File]()

    init() {}

    init(_ folder: FolderNode, depth: Int, duplicating: Bool = false) throws {
        try scan(folder, path: [], depth: depth, duplicating: duplicating)
        files.sort { $0.path.lexicographicallyPrecedes($1.path) }
    }

    static func recoveryItem(_ name: String) -> Bool {
        for prefix in [".slug-trash-", ".slug-undo-", ".slug-folder-"] where name.hasPrefix(prefix) {
            if UUID(uuidString: String(name.dropFirst(prefix.count))) != nil { return true }
        }
        return false
    }

    static func checkCatalog(_ name: String) throws {
        let lower = name.lowercased()
        if lower == "captureone" || lower.hasSuffix(".cocatalog") || lower.hasSuffix(".cocatalogdb") {
            throw RemoteError("This folder contains Capture One settings or a catalog.")
        }
    }

    private mutating func scan(_ folder: FolderNode, path: [String], depth: Int, duplicating: Bool) throws {
        guard depth <= 64 else { throw RemoteError("This folder would exceed the server’s depth limit.") }
        var before = stat(), after = stat()
        try check(fstat(folder.fd, &before))
        try Directory.entries(in: folder.fd, includingHidden: true) { name, entry in
            if duplicating && Self.recoveryItem(name) { return }
            try Self.checkCatalog(name)
            guard entry.st_dev == before.st_dev else { throw RemoteError("The folder contains a mounted volume.") }
            let next = path + [name]
            switch entry.st_mode & S_IFMT {
            case S_IFDIR:
                let key = next.joined(separator: "/") + "/"
                directories[key] = folder.volume.identity(entry)
                let child = try FolderNode(in: folder.fd, volume: folder.volume, name: name, expected: folder.volume.identity(entry))
                try scan(child, path: next, depth: depth + 1, duplicating: duplicating)
            case S_IFREG where entry.st_nlink == 1 && entry.st_size >= 0:
                files.append(File(path: next, name: name, revision: folder.volume.fileRevision(entry), bytes: Int64(entry.st_size)))
            default:
                throw RemoteError("Check \(name). The folder contains a link or special file.")
            }
        }
        try check(fstat(folder.fd, &after))
        guard folder.volume.fileRevision(before) == folder.volume.fileRevision(after) else { throw XMPStoreError.sourceChanged }
    }

    func verify(_ saved: FolderInventory, journal: Journal) throws {
        guard directories == saved.directories, files.count == saved.files.count else { throw XMPStoreError.sourceChanged }
        for (current, original) in zip(files, saved.files) {
            guard current.path == original.path, current.bytes == original.bytes,
                  journal.recognizes(original.revision, as: current.revision) else { throw XMPStoreError.sourceChanged }
        }
    }
}
