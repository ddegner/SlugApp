import Foundation
import FrameReviewMetadata

/// A Finder drop owns only its explicit files. A Slug: drag keeps the selected
/// captures so the transfer planner can include companions from earlier saves.
public struct PhotoDropPlan: Sendable {
    public enum Input: Sendable {
        case files([URL])
        case photos([PhotoCapture])
    }

    public let groups: [PhotoCopyGroup]
    /// Staged files can be copied, but never removed from a photographer's folder.
    public let movingGroups: Range<Int>
    public let copyInPlace: Bool

    /// Resolve the destructive part only after Skip, Keep Both and Replace
    /// have selected the final files. The source of a plain copy stays put.
    public func filesToRemove(in job: FileJob) -> [URL] {
        var files = [URL]()
        for item in job.items {
            if movingGroups.contains(item.group) { files.append(item.source) }
            if item.reviewedReplacement != nil { files.append(item.destination) }
        }
        return files
    }

    @concurrent public static func prepare(
        _ input: Input, staged: [URL], move: Bool, destination: URL, identity: FolderScanRootIdentity
    ) async throws -> Self? {
        try Task.checkCancellation()
        let plan = try group(input, staged: staged, move: move, target: destination.resolvingSymlinksInPath())
        guard FolderScanRootIdentity.identity(at: destination) == identity else { return nil }
        return plan
    }

    /// The upload worker resolves its destination on the server. The Mac
    /// still groups the exact same source files, without any removals.
    static func uploadGroups(_ input: Input, staged: [URL]) throws -> [PhotoCopyGroup] {
        try group(input, staged: staged, move: false, target: nil).groups
    }

    private static func group(_ input: Input, staged: [URL], move: Bool, target: URL?) throws -> Self {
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
                if move, let target, resolve(capture.directory).path == target.path { continue }
                groups.append(PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture))
            }
        case .files(let files):
            groups = try fileGroups(files, excluding: move ? target : nil, resolve: resolve)
        }
        let movingGroups = 0..<(move ? groups.count : 0)
        if !staged.isEmpty {
            groups += try fileGroups(staged, excluding: target, resolve: resolve)
        }
        let copyInPlace = !move && groups.allSatisfy { group in
            guard let target, let first = group.files.first else { return false }
            return resolve(first.deletingLastPathComponent()).path == target.path
        }
        try Task.checkCancellation()
        return Self(groups: groups, movingGroups: movingGroups, copyInPlace: copyInPlace)
    }

    /// Resolve only the pasted names. Keep unassigned files as individual
    /// transfers and preserve pasteboard order within each Keep Both group.
    private static func fileGroups(
        _ sources: [URL], excluding excluded: URL?, resolve: (URL) -> URL
    ) throws -> [PhotoCopyGroup] {
        var seen = Set<String>()
        var caseSensitivity: [URL: Bool] = [:]
        var stems: [String: [PlannedPhotoMember]] = [:]
        var groups: [[URL]] = []
        for file in sources {
            try Task.checkCancellation()
            let parent = resolve(file.deletingLastPathComponent())
            if parent.path == excluded?.path { continue }
            let caseSensitive = caseSensitivity[parent] ?? PhotoLibrary.caseSensitiveNames(at: parent)
            caseSensitivity[parent] = caseSensitive
            let resolved = parent.appendingPathComponent(file.lastPathComponent, isDirectory: false)
            guard seen.insert(PhotoLibrary.identifierComponent(resolved.path, caseSensitive: caseSensitive)).inserted else { continue }
            let index = groups.count
            groups.append([file])
            guard let member = PlannedPhotoMember(file.lastPathComponent, group: index) else { continue }
            let stem = PhotoLibrary.captureID(for: resolved, caseSensitive: caseSensitive)
            stems[stem, default: []].append(member)
        }
        for files in stems.values where files.count > 1 {
            try Task.checkCancellation()
            for photo in CaptureGroup.photos(in: files) where !photo.ambiguous {
                let indices = (photo.images + photo.companions).map(\.group).sorted()
                guard let first = indices.first else { continue }
                for index in indices.dropFirst() {
                    groups[first].append(contentsOf: groups[index])
                    groups[index].removeAll()
                }
            }
        }
        return groups.compactMap { $0.isEmpty ? nil : PhotoCopyGroup(files: $0) }
    }
}
