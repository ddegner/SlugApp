import Foundation

/// A Finder drop owns only its explicit files. A Slug: drag keeps the selected
/// captures so the transfer planner can include companions from earlier saves.
public struct PhotoDropPlan: Sendable {
    public enum Input: Sendable {
        case files([URL])
        case photos([PhotoCapture])
    }

    public let groups: [PhotoCopyGroup]
    /// Staged files can be copied, but never removed from a photographer's folder.
    public let originalGroupCount: Int
    public let copyInPlace: Bool

    @concurrent public static func prepare(
        _ input: Input, staged: [URL], move: Bool, destination: URL, identity: FolderScanRootIdentity
    ) async throws -> Self? {
        try Task.checkCancellation()
        let target = destination.resolvingSymlinksInPath()
        var parents: [URL: URL] = [:]
        func resolve(_ directory: URL) -> URL {
            if let parent = parents[directory] { return parent }
            let parent = directory.resolvingSymlinksInPath()
            parents[directory] = parent
            return parent
        }

        var groups: [PhotoCopyGroup] = []
        switch input {
        case .photos(let captures):
            for capture in captures {
                try Task.checkCancellation()
                if move && resolve(capture.directory).path == target.path { continue }
                groups.append(PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture))
            }
        case .files(let files):
            groups = try fileGroups(files, excluding: move ? target : nil, resolve: resolve)
        }
        let originalGroupCount = groups.count
        if !staged.isEmpty {
            groups += try fileGroups(staged, excluding: target, resolve: resolve)
        }
        let copyInPlace = !move && groups.allSatisfy { group in
            guard let first = group.files.first else { return false }
            return resolve(first.deletingLastPathComponent()).path == target.path
        }
        try Task.checkCancellation()
        guard FolderScanRootIdentity.identity(at: destination) == identity else { return nil }
        return Self(groups: groups, originalGroupCount: originalGroupCount, copyInPlace: copyInPlace)
    }

    /// Group only the URLs on the pasteboard so explicitly dragged companions
    /// share one Keep Both suffix. A Move has the same membership as a Copy.
    private static func fileGroups(
        _ sources: [URL], excluding excluded: URL?, resolve: (URL) -> URL
    ) throws -> [PhotoCopyGroup] {
        var seen = Set<URL>()
        var caseSensitivity: [URL: Bool] = [:]
        var stems: [String: Int] = [:]
        var groups: [[URL]] = []
        for file in sources where seen.insert(file).inserted {
            try Task.checkCancellation()
            let parent = resolve(file.deletingLastPathComponent())
            if parent.path == excluded?.path { continue }
            guard let kind = PhotoFile.Kind.from(extension: file.pathExtension) else {
                groups.append([file])
                continue
            }
            let caseSensitive = caseSensitivity[parent] ?? PhotoLibrary.caseSensitiveNames(at: parent)
            caseSensitivity[parent] = caseSensitive
            let stem = PhotoLibrary.captureID(for: parent.appending(path: file.lastPathComponent), caseSensitive: caseSensitive)
            if let index = stems[stem], !groups[index].contains(where: { PhotoFile.Kind.from(extension: $0.pathExtension) == kind }) {
                groups[index].append(file)
            } else {
                stems[stem] = groups.count
                groups.append([file])
            }
        }
        return groups.map { PhotoCopyGroup(files: $0) }
    }
}
