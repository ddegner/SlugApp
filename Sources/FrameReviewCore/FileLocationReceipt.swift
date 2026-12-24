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
    fileprivate var reviewedURL: URL?
    private(set) var isDropOutput: Bool?

    init(original: URL, folder: JobDirectory, version: FileVersion, digest: String? = nil) {
        self.original = original
        self.parent = folder.identity
        self.volume = folder.volumeUUID
        self.version = version
        self.digest = digest
    }

    /// Journal expansion is in memory. Check the whole group in reverseLocations.
    init(copy item: FileJobItem) throws {
        guard let version = item.verifiedCopyVersion else { throw FileOperationError.changed(item.destination) }
        original = item.destination
        parent = item.folderIdentity
        volume = item.volumeUUID
        self.version = version
        digest = item.verifiedSHA256
        isDropOutput = item.explicitFile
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
    fileprivate mutating func prepareForReplay(restored: Restoration?, afterRemoving earlier: Self?) throws -> JobDirectory {
        let folder = try checkedFolder()
        if trash == nil, let restored {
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
        // Review uses the kernel path, while transfers use Foundation's resolved
        // path (e.g. /private/var and /var). Both refer to the pinned directory.
        let directory = try? JobDirectory.descriptorURL(folder.descriptor, directory: folder.url)
        let reviewed = directory?.appendingPathComponent(original.lastPathComponent, isDirectory: false)
        result.reviewedURL = reviewed == original ? nil : reviewed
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
        // Restore retired originals before removing copies, then restore displaced destinations.
        var locations = job.items.compactMap(\.sourceRetirement)
        var displaced: [FileLocationReceipt] = []
        for item in job.items where item.canUndoCopy {
            try Task.checkCancellation()
            locations.append(try FileLocationReceipt(copy: item))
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
            let change = receipt.reviewedURL.flatMap { restored[$0] } ?? restored[receipt.original]
            let folder = try receipt.prepareForReplay(restored: change, afterRemoving: vacating[receipt.original])
            receipts[index] = receipt
            if receipt.trash == nil { vacating[receipt.original] = receipt }
            // Redo publishes the dropped files again. Undo may restore a source
            // next to siblings the user deliberately left in place.
            let leaf = receipt.original.lastPathComponent
            if receipt.isDropOutput == true, receipt.trash != nil, let stem = folder.captureStem(leaf) {
                try folder.forEachOtherCompanion(of: leaf, stem: stem) { candidate in
                    guard try folder.regularState(candidate) != nil,
                          try !folder.isIndependentNeighbor(candidate, of: leaf),
                          !vacating.keys.contains(where: {
                              $0.deletingLastPathComponent() == folder.url && folder.matches($0.lastPathComponent, candidate)
                          }) else { return }
                    throw FileOperationError.companionDestinationConflict(
                        destination: receipt.original, existing: folder.url.appendingPathComponent(candidate)
                    )
                }
            }
            try folder.checkCaptureOne()
            try checkCaptureOneSource(receipt.original, in: folder)
        }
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
