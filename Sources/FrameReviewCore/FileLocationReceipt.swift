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
    fileprivate var version: FileVersion
    private let device: Int32?
    private var beforeTrash: FileVersion?
    fileprivate var reviewedURL: URL?
    fileprivate var isDropOutput: Bool?

    init(original: URL, folder: JobDirectory, version: FileVersion) {
        self.original = original
        self.parent = folder.identity
        self.volume = folder.volumeUUID
        self.version = version
        self.device = folder.device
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

    fileprivate func rebinding(_ restored: Restoration?) throws -> Self {
        guard let restored, trash == nil, let device,
              original == restored.after.url || reviewedURL == restored.after.url,
              PhotoFile(url: restored.after.url, kind: restored.before.kind, version: version, device: device) == restored.before
        else { return self }
        var result = self
        result.version = try FileVersion.read(original, matching: restored.after)
        return result
    }

    /// A displaced file travels through a private directory so Trash keeps its
    /// visible filename. Its restore location is the reviewed output directory.
    func restoringTo(_ destination: URL, in folder: JobDirectory, replacing reviewed: FileVersion) throws -> Self {
        guard let trash else { throw FileOperationError.invalidRecipe }
        var result = Self(original: destination, folder: folder, version: version)
        result.trash = trash
        result.beforeTrash = reviewed
        return result
    }

    func validate(afterRemoving earlier: Self? = nil) throws -> JobDirectory {
        let directory = original.deletingLastPathComponent()
        let folder = try JobDirectory(url: directory, writable: true)
        let expected = trash == nil ? version : earlier?.version
        guard folder.url.path == directory.path, folder.identity == parent, folder.volumeUUID == volume,
              try folder.version(original.lastPathComponent) == expected else {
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
        result.beforeTrash = version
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
    func verifiedCopyLocation(_ item: FileJobItem, restored: FileLocationReceipt.Restoration? = nil) throws -> FileLocationReceipt {
        let folder = try validatedDirectory(for: item)
        guard let version = item.verifiedCopyVersion else { throw FileOperationError.changed(item.destination) }
        let receipt = try FileLocationReceipt(original: item.destination, folder: folder, version: version).rebinding(restored)
        guard try folder.version(item.destination.lastPathComponent) == receipt.version else {
            throw FileOperationError.changed(item.destination)
        }
        return receipt
    }

    /// Verify lazily at Undo, not on the interactive path after an Ingest.
    public func copyLocations(for jobID: UUID, restored: [URL: FileLocationReceipt.Restoration] = [:]) throws -> [FileLocationReceipt] {
        guard let job = try journal.load(jobID), job.kind == .copy else { throw FileOperationError.invalidRecipe }
        // Restore retired originals before removing copies, then restore displaced destinations.
        var locations = job.items.compactMap(\.sourceRetirement)
        var displaced: [FileLocationReceipt] = []
        for item in job.items where item.canUndoCopy {
            try Task.checkCancellation()
            var receipt = try verifiedCopyLocation(item, restored: restored[item.destination])
            receipt.isDropOutput = item.explicitFile
            locations.append(receipt)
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
        let receipts = try restored.isEmpty ? receipts : receipts.map { receipt in
            try receipt.rebinding(receipt.reviewedURL.flatMap { restored[$0] } ?? restored[receipt.original])
        }
        var vacating: [URL: FileLocationReceipt] = [:]
        for receipt in receipts {
            try Task.checkCancellation()
            let folder = try receipt.validate(afterRemoving: vacating[receipt.original])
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
