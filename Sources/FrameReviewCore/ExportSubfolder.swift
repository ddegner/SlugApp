import Darwin
import Foundation

/// Walk only descendants of the chosen folder. Never follow links supplied in a client folder.
public enum ExportSubfolder {
    /// Keep the host's photo boundaries when Local Folder flattens the per-photo staging directories.
    static func checkPhotoNames(_ captures: [ExportPreparedCapture], in url: URL) throws {
        try checkPhotoNames(captures.map { $0.files.map { ($0.path as NSString).lastPathComponent } }, in: url)
    }

    static func checkPhotoNames(_ groups: [[String]], in url: URL) throws {
        let output = try JobDirectory(url: url, writable: false, resolvingLinks: false)
        var planned: [String: [PlannedPhotoMember]] = [:]
        for (group, names) in groups.enumerated() {
            try Task.checkCancellation()
            var photoStem: String?
            for name in names {
                guard let stem = output.captureStem(name), let member = PlannedPhotoMember(name, group: group),
                      photoStem == nil || photoStem == stem else {
                    throw ExportProtocolError.invalidManifest("Choose one filename stem for the photo and its companions.")
                }
                photoStem = stem
                planned[stem, default: []].append(member)
            }
        }
        let names = try output.photoNames(for: Set(planned.keys))
        for (stem, incoming) in planned {
            try Task.checkCancellation()
            let existing = names[stem, default: []].compactMap { PlannedPhotoMember($0, group: -1) }
            guard PlannedPhotoMember.keepsSeparate(incoming, from: existing) else {
                let filename = incoming.first?.name ?? stem
                throw ExportProtocolError.invalidManifest("Exporting \(filename) would change which files belong to a photo. Choose a different name or folder.")
            }
        }
    }

    @concurrent public static func prepare(_ destination: String, in root: IngestDirectorySnapshot,
                                    excluding privateDirectory: URL? = nil) async throws -> IngestDirectorySnapshot {
        let target = URL(filePath: destination, directoryHint: .isDirectory)
        let error = ExportProtocolError.invalidManifest("Check the export subfolder and choose the destination again.")
        guard target.pathComponents.starts(with: root.url.pathComponents),
              privateDirectory.map({ !target.pathComponents.starts(with: $0.pathComponents) }) ?? true else { throw error }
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
