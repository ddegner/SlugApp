import Darwin
import Foundation

/// Walk only descendants of the chosen folder. Never follow links supplied in a client folder.
public enum ExportSubfolder {
    @concurrent public static func prepare(_ destination: String, in root: IngestDirectorySnapshot,
                                    excluding privateDirectory: URL) async throws -> IngestDirectorySnapshot {
        let target = URL(filePath: destination, directoryHint: .isDirectory)
        let error = ExportProtocolError.invalidManifest("Check the export subfolder and choose the destination again.")
        guard target.pathComponents.starts(with: root.url.pathComponents),
              !target.pathComponents.starts(with: privateDirectory.pathComponents) else { throw error }
        guard IngestDirectorySnapshot(root.url) == root else {
            throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
        }
        if target.path == root.url.path { return root }
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = open(root.url.path, flags)
        guard descriptor >= 0 else { throw error }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_ino == root.inode, info.st_dev == root.device else { throw error }
        for component in target.pathComponents.dropFirst(root.url.pathComponents.count) {
            try Task.checkCancellation()
            try TransferNaming.validateComponent(component)
            guard mkdirat(descriptor, component, 0o755) == 0 || errno == EEXIST else { throw error }
            let child = openat(descriptor, component, flags)
            guard child >= 0 else { throw error }
            close(descriptor)
            descriptor = child
        }
        guard let snapshot = IngestDirectorySnapshot(target), snapshot.url.path == target.path,
              fstat(descriptor, &info) == 0, info.st_dev == snapshot.device, info.st_ino == snapshot.inode else { throw error }
        return snapshot
    }
}
