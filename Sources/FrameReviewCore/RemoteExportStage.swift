import Darwin
import Foundation
import SlugWire

/// A private input tree. Extensions get only the files and fields the ordinary
/// export stager admits. Native applications need permanent, named copies.
public struct RemoteExportStage: Sendable {
    private let root: IngestDirectorySnapshot
    private let destination: IngestDirectorySnapshot?

    @concurrent public static func create(beside destination: IngestDirectorySnapshot?) async throws -> Self {
        if let destination, IngestDirectorySnapshot(destination.url) != destination {
            throw RemoteError("The destination changed. Choose the folder again.")
        }
        let folder = (destination?.url ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent(".slug-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        guard let root = IngestDirectorySnapshot(folder) else {
            try? FileManager.default.removeItem(at: folder)
            throw RemoteError("Could not prepare a private export folder.")
        }
        return Self(root: root, destination: destination)
    }

    @concurrent public func discardInputs() async { remove() }

    public func remove() {
        guard IngestDirectorySnapshot(root.url) == root else { return }
        try? FileManager.default.removeItem(at: root.url)
    }

    @concurrent public func folder(at index: Int) async throws -> URL {
        try Task.checkCancellation()
        guard IngestDirectorySnapshot(root.url) == root else { throw XMPStoreError.sourceChanged }
        let folder = root.url.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    @concurrent public static func verify(_ files: [PhotoFile]) async throws -> PhotoCapture {
        try Task.checkCancellation()
        return try checkedPhoto(files)
    }

    private static func checkedPhoto(_ files: [PhotoFile]) throws -> PhotoCapture {
        guard let first = files.first(where: { $0.kind.isImage }),
              let photo = try PhotoLibrary.currentCapture(containing: first.url),
              !photo.hasAmbiguousCompanions, Set(photo.files) == Set(files) else {
            throw RemoteError("The files for \(files.first?.url.lastPathComponent ?? "a photo") changed. Check its companions.")
        }
        return photo
    }

    /// Keep each photo's names together. Different paths can resolve to the
    /// same directory, so check all photos bound for that directory at once.
    public static func checkNames(_ names: [Set<String>], in folders: [IngestDirectorySnapshot]) throws {
        guard names.count == folders.count else { throw XMPStoreError.sourceChanged }
        let groups = Dictionary(grouping: folders.indices) { "\(folders[$0].device):\(folders[$0].inode)" }
        for indices in groups.values {
            try checkNames(indices.map { names[$0] }, in: folders[indices[0]])
        }
    }

    /// Check existing leaves and which photo would own each companion after
    /// flattening a selection. AppKit promises may arrive in any order.
    public static func checkNames(_ groups: [Set<String>], in destination: IngestDirectorySnapshot) throws {
        let url = destination.url
        guard IngestDirectorySnapshot(url) == destination else { throw XMPStoreError.sourceChanged }
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: url)
        var used = Set<String>()
        for names in groups {
            try Task.checkCancellation()
            for name in names {
                guard SlugWire.isLeaf(name) else { throw RemoteError("Invalid download name.") }
                let path = url.appendingPathComponent(name)
                var status = stat()
                guard used.insert(PhotoLibrary.identifierComponent(name, caseSensitive: caseSensitive)).inserted,
                      lstat(path.path, &status) != 0, errno == ENOENT else {
                    throw RemoteError("\(name) already exists. Choose a different folder.")
                }
            }
        }
        try ExportSubfolder.checkPhotoNames(groups.map { Array($0) }, in: url)
    }

    /// Check the entire delivery first, then publish without replacing existing
    /// names. The copies belong to the photographer, even if a later open fails.
    @concurrent public func publish(_ photos: [PhotoCapture], to folders: [IngestDirectorySnapshot],
                                    keeping names: [Set<String>]) async throws -> [PhotoCapture] {
        guard let destination, IngestDirectorySnapshot(destination.url) == destination, folders.count == photos.count,
              names.count == photos.count, IngestDirectorySnapshot(root.url) == root else {
            throw RemoteError("Choose the export folder again.")
        }
        let selected = try photos.enumerated().map { index, photo in
            let members = photo.files.filter { names[index].contains($0.url.lastPathComponent) }
            guard members.count == names[index].count, members.contains(where: { $0.kind.isImage }),
                  photo.directory == root.url.appendingPathComponent(String(index), isDirectory: true),
                  folders[index].url.pathComponents.starts(with: destination.url.pathComponents) else {
                throw XMPStoreError.sourceChanged
            }
            return members
        }
        try Self.checkNames(names, in: folders)
        var finished = [[PhotoFile]]()
        for index in photos.indices {
            try Task.checkCancellation()
            let folder = folders[index]
            let fd = open(folder.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
            guard fd >= 0 else { throw XMPStoreError.sourceChanged }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == folder.device, info.st_ino == folder.inode,
                  IngestDirectorySnapshot(folder.url) == folder else { throw XMPStoreError.sourceChanged }
            var copies = [PhotoFile]()
            for file in selected[index] {
                let leaf = file.url.lastPathComponent
                let path = folder.url.appendingPathComponent(leaf)
                guard file.isCurrent(),
                      renameatx_np(AT_FDCWD, file.url.path, fd, leaf, UInt32(RENAME_EXCL)) == 0,
                      let copy = PhotoFile(url: path, kind: file.kind), copy.matchesAfterMove(file.usingPath(path)) else {
                    throw RemoteError("Could not save \(leaf). Check the completed copies before trying again.")
                }
                copies.append(copy)
            }
            finished.append(copies)
        }
        try Task.checkCancellation()
        return try finished.map(Self.checkedPhoto)
    }
}
