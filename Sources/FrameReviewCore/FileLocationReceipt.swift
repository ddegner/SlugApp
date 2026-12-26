import Foundation

/// Finder chooses the location. Neither the original name nor the absence
/// of a file at that name establishes where to restore it from.
func moveItemToTrash(_ original: URL) throws -> URL {
    var destination: NSURL?
    try FileManager.default.trashItem(at: original, resultingItemURL: &destination)
    guard let url = destination as URL? else { throw FileOperationError.unverified(original) }
    return url
}

/// A reversible location change. Restoring a file requires the exact Trash
/// item, the original directory and a vacant name. Never recreate lost bytes.
public struct FileLocationReceipt: Codable, Sendable {
    public typealias Restoration = (before: PhotoFile, after: PhotoFile)
    public let original: URL
    public private(set) var trash: URL?
    private let parent: FileIdentity
    private let volume: String?
    private var version: FileVersion
    private let digest: String?
    private var device: Int32?
    private var beforeTrash: FileVersion?
    private var reviewedURL: URL?
    /// The revisions that can legitimately rejoin this photo after a partial
    /// reversal. A Finder source has no photo scope and restores by exact path.
    fileprivate var photoMembers: [URL: FileVersion]?
    /// Link a verified output to its retired source only when expanding the journal.
    /// Undo and Redo keep the link as the two locations trade places.
    private(set) var movedFrom: URL?

    init(original: URL, folder: JobDirectory, version: FileVersion, digest: String? = nil) {
        self.original = original
        self.parent = folder.identity
        self.volume = folder.volumeUUID
        self.version = version
        self.digest = digest
    }

    /// Journal expansion is in memory. Check the whole group in reverseLocations.
    init(copy item: FileJobItem, members: [URL: FileVersion] = [:]) throws {
        guard let version = item.verifiedCopyVersion else { throw FileOperationError.changed(item.destination) }
        original = item.destination
        parent = item.folderIdentity
        volume = item.volumeUUID
        self.version = version
        digest = item.verifiedSHA256
        photoMembers = members
        movedFrom = item.sourceRetirement?.original
    }

    static func photoGroup(_ files: [Self]) -> [Self] {
        let members = Dictionary(uniqueKeysWithValues: files.map { ($0.original, $0.version) })
        return files.map { file in
            var result = file
            result.photoMembers = members
            return result
        }
    }

    /// Rebuild the membership just before removal without opening a Trash item.
    var removedPhotoFile: PhotoFile? {
        guard trash != nil, let device, let kind = PhotoFile.Kind.from(extension: original.pathExtension) else { return nil }
        return PhotoFile(url: original, kind: kind, version: beforeTrash ?? version, device: device)
    }

    /// Reconstruct the two verified revisions from the receipt, never by
    /// assuming the file now occupying a path was the one Slug: restored.
    public var restorations: [Restoration] {
        guard trash == nil, let beforeTrash, let device,
              let kind = PhotoFile.Kind.from(extension: original.pathExtension) else { return [] }
        return [original, reviewedURL].compactMap { $0 }.map { url in
            (PhotoFile(url: url, kind: kind, version: beforeTrash, device: device),
             PhotoFile(url: url, kind: kind, version: version, device: device))
        }
    }

    /// A displaced file travels through a private directory so Trash keeps its
    /// visible filename. Its restore location is the reviewed output directory.
    func restoringTo(_ destination: URL, in folder: JobDirectory, replacing reviewed: FileVersion) throws -> Self {
        guard let trash else { throw FileOperationError.invalidRecipe }
        var result = Self(original: destination, folder: folder, version: version, digest: digest)
        result.trash = trash
        result.device = folder.device
        result.beforeTrash = reviewed
        return result
    }

    private func checkedFolder() throws -> JobDirectory {
        let directory = original.deletingLastPathComponent()
        let folder = try JobDirectory(url: directory, writable: true)
        guard folder.url.path == directory.path, folder.identity == parent, folder.volumeUUID == volume else {
            throw FileOperationError.changed(original)
        }
        return folder
    }

    /// Resolve history once for the whole group. Each move then uses the
    /// exact version observed here, just like a newly submitted command.
    fileprivate mutating func prepareForReplay(restored revisions: [URL: Restoration], afterRemoving earlier: Self?) throws -> JobDirectory {
        let folder = try checkedFolder()
        // Review uses the kernel path. Transfers can use an alias such as /var.
        // Match verified metadata changes even on the first Undo of a journaled copy.
        if trash != nil || !revisions.isEmpty {
            let directory = try? JobDirectory.descriptorURL(folder.descriptor, directory: folder.url)
            let reviewed = directory?.appendingPathComponent(original.lastPathComponent, isDirectory: false)
            reviewedURL = reviewed == original ? nil : reviewed
        }
        if trash == nil, let restored = reviewedURL.flatMap({ revisions[$0] }) ?? revisions[original] {
            let prior = restored.before
            let recorded = PhotoFile(url: prior.url, kind: prior.kind, version: version, device: folder.device)
            if recorded.matchesAfterMove(prior) {
                // Metadata Undo restored the bytes it started with. A status
                // change before that edit still belongs to the copy's history.
                version = try folder.historyVersion(of: restored.after, digest: digest, priorStatusChanged: recorded != prior)
                beforeTrash = version
                return folder
            }
        }
        let current = try folder.version(original.lastPathComponent)
        if trash != nil, current != earlier?.version { throw FileOperationError.changed(original) }
        let url = trash ?? original
        guard let observed = try trash.map(FileVersion.read) ?? current, observed.matchesAfterRename(version) else {
            throw FileOperationError.changed(url)
        }
        if observed != version { try observed.checkHistoryDigest(digest, at: url) }
        if trash == nil { beforeTrash = version }
        version = observed
        return folder
    }

    /// Check the final contents once per stem before the first move. A stopped
    /// reversal may leave some of the original photo in place.
    fileprivate static func checkRestorations(_ receipts: [Self]) throws {
        guard receipts.contains(where: { $0.trash != nil && $0.photoMembers != nil }) else { return }
        for (_, changes) in Dictionary(grouping: receipts, by: { $0.original.deletingLastPathComponent() }) {
            let restoring = changes.filter { $0.trash != nil && $0.photoMembers != nil }
            guard let first = restoring.first else { continue }
            let folder = try first.checkedFolder()
            let groups = Dictionary(grouping: restoring) { folder.captureStem($0.original.lastPathComponent) }
            let names = try folder.photoNames(for: Set(groups.keys.compactMap { $0 }))
            let vacating = Set(changes.lazy.filter { $0.trash == nil }.map { folder.normalizedName($0.original.lastPathComponent) })
            for (stem, group) in groups {
                guard let stem, let target = group.first else { continue }
                try Task.checkCancellation()
                guard let neighbors = names[stem] else { continue }
                var planned = group.map { $0.original.lastPathComponent }
                var other: [String] = []
                for member in neighbors where !vacating.contains(folder.normalizedName(member)) {
                    let url = folder.url.appendingPathComponent(member, isDirectory: false)
                    if let expected = group.lazy.compactMap({ $0.photoMembers?[url] }).first {
                        guard try folder.version(member) == expected else { throw FileOperationError.changed(url) }
                        planned.append(member)
                    } else {
                        other.append(member)
                    }
                }
                if let conflict = PlannedPhotoMember.conflict(planned, with: other) {
                    throw FileOperationError.companionDestinationConflict(
                        destination: target.original, existing: folder.url.appendingPathComponent(conflict)
                    )
                }
            }
        }
    }

    /// After a partial removal, the other members may have passed through a
    /// previous Undo. Carry their checked revisions forward without rereading.
    fileprivate mutating func keepRejoiningVersions(from checked: [URL: Self]) {
        guard trash != nil, let members = photoMembers else { return }
        for (url, previous) in members where url != original {
            guard let current = checked[url]?.version, current != previous else { continue }
            photoMembers?[url] = current
        }
    }

    func validate() throws -> JobDirectory {
        let folder = try checkedFolder()
        guard try folder.version(original.lastPathComponent) == (trash == nil ? version : nil) else {
            throw FileOperationError.changed(original)
        }
        if let trash, try FileVersion.read(trash) != version { throw FileOperationError.changed(trash) }
        return folder
    }

    func moveToTrash(using trashItem: (URL) throws -> URL = moveItemToTrash,
                     beforeTrash: () throws -> Void = {}) throws -> Self {
        guard trash == nil else { throw FileOperationError.invalidRecipe }
        let folder = try validate()
        try beforeTrash()
        try folder.checkPathIdentity()
        let url = try trashItem(original)
        let moved = try FileVersion.read(url)
        guard moved.matchesAfterRename(version) else {
            throw FileOperationError.changed(url)
        }
        var result = self
        result.trash = url
        result.device = folder.device
        result.beforeTrash = self.beforeTrash ?? version
        result.version = moved
        return result
    }

    func restore() throws -> Self {
        guard let trash else { throw FileOperationError.invalidRecipe }
        let folder = try validate()
        try folder.restore(trash, as: original.lastPathComponent, expected: version.identity)
        try folder.sync()
        guard let restored = try folder.version(original.lastPathComponent), restored.matchesAfterRename(version) else {
            throw FileOperationError.unverified(original)
        }
        var result = self
        result.trash = nil
        result.version = restored
        result.device = folder.device
        return result
    }
}

public struct LocationReplayFailure: LocalizedError, Sendable {
    public let verified: [FileLocationReceipt]
    public let stopped: Bool
    public let reason: String
    public init(verified: [FileLocationReceipt], stopped: Bool, reason: String) {
        self.verified = verified
        self.stopped = stopped
        self.reason = reason
    }

    public var errorDescription: String? { reason }
}

extension FileOperations {
    /// Verify lazily at Undo, not on the interactive path after an Ingest.
    public func copyLocations(for jobID: UUID) throws -> [FileLocationReceipt] {
        guard let job = try journal.load(jobID), job.kind == .copy else { throw FileOperationError.invalidRecipe }
        return try Self.copyLocations(for: job.items)
    }

    static func copyLocations(for items: [FileJobItem]) throws -> [FileLocationReceipt] {
        // Restore retired originals before removing copies, then restore displaced destinations.
        var outputs: [Int: [URL: FileVersion]] = [:]
        let retired = Set(items.lazy.filter { $0.sourceRetirement != nil && $0.explicitFile != true }.map(\.group))
        var sources: [Int: [URL: FileVersion]] = [:]
        for item in items {
            try Task.checkCancellation()
            if let version = item.verifiedCopyVersion { outputs[item.group, default: [:]][item.destination] = version }
            if retired.contains(item.group) { sources[item.group, default: [:]][item.source] = item.sourceVersion }
        }
        var locations = items.compactMap { item -> FileLocationReceipt? in
            guard var source = item.sourceRetirement else { return nil }
            if item.explicitFile != true { source.photoMembers = sources[item.group] }
            return source
        }
        var displaced: [FileLocationReceipt] = []
        for item in items where item.canUndoCopy {
            try Task.checkCancellation()
            locations.append(try FileLocationReceipt(copy: item, members: outputs[item.group, default: [:]]))
            if let previous = item.displacedDestination { displaced.append(previous) }
        }
        locations.append(contentsOf: displaced)
        return locations
    }

    public func reverseLocations(_ receipts: [FileLocationReceipt],
                                 restored: [URL: FileLocationReceipt.Restoration] = [:],
                                 didMove: @Sendable (FileLocationReceipt) -> Void) throws -> [FileLocationReceipt] {
        guard !receipts.isEmpty else { throw FileOperationError.invalidRecipe }
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        try checkCaptureOneProtectionAvailable()
        var receipts = receipts
        var vacating: [URL: FileLocationReceipt] = [:]
        for index in receipts.indices {
            try Task.checkCancellation()
            var receipt = receipts[index]
            let folder = try receipt.prepareForReplay(restored: restored, afterRemoving: vacating[receipt.original])
            receipts[index] = receipt
            if receipt.trash == nil { vacating[receipt.original] = receipt }
            try folder.checkCaptureOne()
            try checkCaptureOneSource(receipt.original, in: folder)
        }
        try FileLocationReceipt.checkRestorations(receipts)
        var updated: [FileLocationReceipt] = []
        do {
            for receipt in receipts {
                try Task.checkCancellation()
                let moved = try receipt.trash == nil ? receipt.moveToTrash() : receipt.restore()
                didMove(moved)
                updated.append(moved)
            }
            // A Stop during the last move still needs every verified inverse.
            try Task.checkCancellation()
        } catch {
            guard !updated.isEmpty else { throw error }
            if updated.count < receipts.count {
                for index in updated.indices { updated[index].keepRejoiningVersions(from: vacating) }
            }
            throw LocationReplayFailure(verified: Array(updated.reversed()), stopped: error is CancellationError,
                                        reason: error.localizedDescription)
        }
        return Array(updated.reversed())
    }
}

extension FileJobItem {
    public var canUndoCopy: Bool {
        verifiedCopyVersion != nil && retirementPending != true && role != .rename && reviewedCopyOutput == nil
            && (reviewedReplacement == nil || displacedDestination != nil)
            && stageIdentity != nil
    }
}
