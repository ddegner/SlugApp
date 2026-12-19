import Darwin
import Foundation

/// A folder copy includes ordinary files, hidden files and empty directories.
/// Pin each directory and refuse links, mounts and devices before writing any member.
struct FolderSnapshot: Codable, Equatable, Sendable {
    private(set) var directories: [String: FileIdentity] = [:]
    private(set) var files: [String: FileVersion] = [:]

    init(_ root: JobDirectory, cancellable: Bool = true) throws {
        try enumerate(root, prefix: "", cancellable: cancellable)
    }

    private mutating func enumerate(_ folder: JobDirectory, prefix: String, cancellable: Bool) throws {
        try folder.checkPathIdentity()
        directories[prefix] = folder.identity
        try folder.forEachLeaf(requiringValidNames: true) { name in
            guard name != ".", name != ".." else { return }
            if cancellable { try Task.checkCancellation() }
            let path = prefix + name
            let url = folder.url.appendingPathComponent(name)
            guard let state = try folder.state(name) else { throw FileOperationError.changed(url) }
            switch state.st_mode & S_IFMT {
            case S_IFREG:
                guard files[path] == nil else { throw FileOperationError.duplicateDestination(url) }
                files[path] = try FileVersion(state: state, url: url)
            case S_IFDIR:
                guard directories[path + "/"] == nil,
                      let child = try folder.openSubfolderIfPresent(name, writable: false),
                      child.identity == FileIdentity(state) else { throw FileOperationError.changed(url) }
                try enumerate(child, prefix: path + "/", cancellable: cancellable)
            default:
                throw FileOperationError.unavailable(url, "This folder contains a link or special file that cannot be copied safely.")
            }
        }
        try folder.checkPathIdentity()
    }

    func copy(from source: JobDirectory, into target: JobDirectory, under parent: JobDirectory,
              verified: inout FolderSnapshot) throws -> JobDirectory {
        try copyMembers(from: source, into: target, prefix: "", verified: &verified)
        guard verified.files.keys == files.keys, verified.directories.keys == directories.keys,
              let staged = try parent.openSubfolderIfPresent(target.url.lastPathComponent),
              staged.identity == verified.directories[""] else { throw FileOperationError.unverified(target.url) }
        // The full staged tree is checked immediately before its exclusive rename.
        return staged
    }

    init() {}

    /// A private staging directory may have acquired unrelated contents or edits.
    /// Preserve anything absent from the copy receipt, including replacement files.
    func discardUnpublished(in parent: JobDirectory, name: String, prefix: String = "") {
        guard let identity = directories[prefix],
              let folder = try? parent.openSubfolderIfPresent(name, writable: false),
              folder.identity == identity else { return }
        try? folder.forEachLeaf { leaf in
            guard leaf != ".", leaf != ".." else { return }
            let path = prefix + leaf
            if let version = files[path] {
                guard let opened = try? ReadFile(folder: folder, name: leaf), opened.version == version else { return }
                withExtendedLifetime(opened) {
                    try? folder.removePrivateFile(opened.url, opened: opened.descriptor)
                }
            } else if directories[path + "/"] != nil {
                discardUnpublished(in: folder, name: leaf, prefix: path + "/")
            }
        }
        parent.removeEmptySubfolder(name, identity: identity)
    }

    private func copyMembers(from source: JobDirectory, into target: JobDirectory, prefix: String,
                             verified: inout FolderSnapshot) throws {
        verified.directories[prefix] = target.identity
        guard directories[prefix] == source.identity else { throw FileOperationError.changed(source.url) }
        try source.forEachLeaf(requiringValidNames: true) { name in
            guard name != ".", name != ".." else { return }
            try Task.checkCancellation()
            let path = prefix + name
            let url = source.url.appendingPathComponent(name)
            if let expected = files[path] {
                let input = try ReadFile(folder: source, name: name)
                guard input.version == expected else { throw FileOperationError.changed(url) }
                verified.files[path] = try input.copyVerified(to: target, name: name)
            } else {
                guard directories[path + "/"] != nil,
                      let child = try source.openSubfolderIfPresent(name, writable: false) else {
                    throw FileOperationError.changed(url)
                }
                let output = try target.createSubfolder(name)
                try copyMembers(from: child, into: output, prefix: path + "/", verified: &verified)
            }
        }
        try source.checkPathIdentity()
        try target.checkPathIdentity()
        guard fcopyfile(source.descriptor, target.descriptor, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw ioError(target.url)
        }
        // COPYFILE_STAT can restore an earlier birth time. Bind that new identity to the pinned inode.
        var state = stat()
        guard fstat(target.descriptor, &state) == 0, state.st_ino == target.identity.inode else {
            throw FileOperationError.changed(target.url)
        }
        verified.directories[prefix] = FileIdentity(state)
        try target.sync()
    }
}

extension ReadFile {
    /// Use descriptor-based copying to retain resource forks, Finder tags and permissions.
    func copyVerified(to target: JobDirectory, name: String) throws -> FileVersion {
        let output = target.url.appendingPathComponent(name)
        let descriptor = openat(target.descriptor, name, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ioError(output) }
        var verified = false
        defer {
            if !verified { try? target.removePrivateFile(output, opened: descriptor) }
            _ = close(descriptor)
        }
        guard fcopyfile(self.descriptor, descriptor, nil, copyfile_flags_t(COPYFILE_ALL)) == 0,
              fsync(descriptor) == 0, lseek(self.descriptor, 0, SEEK_SET) == 0 else { throw ioError(output) }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw ioError(output) }
        let reopened = try ReadFile(folder: target, name: name)
        guard try reopened.version == FileVersion(state: state, url: output),
              try consume() == reopened.consume() else { throw FileOperationError.unverified(output) }
        verified = true
        return reopened.version
    }
}

/// A reversible folder location. Reject later edits before moving even one member.
public struct FolderLocationReceipt: Codable, Sendable {
    public let original: URL
    public internal(set) var trash: URL?
    let parent: FileIdentity
    let volume: String?
    let snapshot: FolderSnapshot
    public var byteCount: Int {
        512 + snapshot.files.keys.reduce(0) { $0 + 256 + $1.utf8.count }
            + snapshot.directories.keys.reduce(0) { $0 + 128 + $1.utf8.count }
    }

    func validate(cancellable: Bool = true, forReversal: Bool = true) throws -> JobDirectory {
        // Finder can move to Trash on volumes that do not support our exclusive restore operation.
        let root = try JobDirectory(url: original.deletingLastPathComponent(), writable: forReversal)
        let vacant = try !root.contains(original.lastPathComponent)
        guard root.identity == parent, root.volumeUUID == volume, (trash != nil) == vacant else {
            throw FileOperationError.changed(original)
        }
        let current = trash ?? original
        let folder: JobDirectory?
        if let trash {
            folder = try JobDirectory(url: trash, writable: false, resolvingLinks: false)
        } else {
            folder = try root.openSubfolderIfPresent(original.lastPathComponent, writable: false)
        }
        guard let folder, folder.device == root.device, folder.identity == snapshot.directories[""],
              try FolderSnapshot(folder, cancellable: cancellable) == snapshot else {
            throw FileOperationError.changed(current)
        }
        return root
    }
}

extension FolderJob.Item {
    /// Only a complete receipt under the original private parent can prove that
    /// this tree never became public. Leave incomplete or changed trees for inspection.
    func cleanUpStage() -> Bool {
        guard kind == .copy || kind == .duplicate, let staging, let stagingIdentity,
              case .location(let copy) = receipt, let destination, destination == copy.original,
              staging.deletingLastPathComponent() == destination.deletingLastPathComponent(),
              staging.lastPathComponent.hasPrefix(".frame-review-folder-copy-"),
              let parent = try? JobDirectory(url: destination.deletingLastPathComponent(), writable: true),
              parent.identity == copy.parent, parent.volumeUUID == copy.volume,
              let stage = try? parent.openSubfolderIfPresent(staging.lastPathComponent),
              stage.identity == stagingIdentity else { return false }
        // A crash after the exclusive rename can leave the pinned, now empty directory.
        // Recheck ownership and use rmdir so unexpected contents are preserved.
        defer { parent.removeEmptySubfolder(staging.lastPathComponent, identity: stagingIdentity) }
        guard outcome == .uncertain, (try? parent.contains(destination.lastPathComponent)) == false,
              let tree = try? stage.openSubfolderIfPresent(destination.lastPathComponent, writable: false),
              (try? FolderSnapshot(tree)) == copy.snapshot else { return false }
        copy.snapshot.discardUnpublished(in: stage, name: destination.lastPathComponent)
        return true
    }
}
