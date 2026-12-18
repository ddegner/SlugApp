import Foundation

/// A reversible location change. Restoring a file requires the exact Trash
/// item, the original directory and a vacant name. Never recreate lost bytes.
public struct FileLocationReceipt: Sendable {
    public let original: URL
    public private(set) var trash: URL?
    private let parent: FileIdentity
    private let volume: String?
    private var version: FileVersion

    init(original: URL, folder: JobDirectory, version: FileVersion) {
        self.original = original
        self.parent = folder.identity
        self.volume = folder.volumeUUID
        self.version = version
    }

    func validate() throws -> JobDirectory {
        let folder = try JobDirectory(url: original.deletingLastPathComponent(), writable: true)
        guard folder.identity == parent, folder.volumeUUID == volume,
              try folder.version(original.lastPathComponent) == (trash == nil ? version : nil) else {
            throw FileOperationError.changed(original)
        }
        if let trash, try FileVersion.read(trash) != version { throw FileOperationError.changed(trash) }
        return folder
    }

    func moveToTrash() throws -> Self {
        guard trash == nil else { throw FileOperationError.invalidRecipe }
        let folder = try validate()
        try folder.checkPathIdentity()
        var destination: NSURL?
        try FileManager.default.trashItem(at: original, resultingItemURL: &destination)
        guard let url = destination as URL? else { throw FileOperationError.unverified(original) }
        let moved = try FileVersion.read(url)
        guard moved.matchesAfterRename(version), try folder.version(original.lastPathComponent) == nil else {
            throw FileOperationError.changed(url)
        }
        var result = self
        result.trash = url
        result.version = moved
        return result
    }

    func restore() throws -> Self {
        guard let trash else { throw FileOperationError.invalidRecipe }
        let folder = try validate()
        let from = try JobDirectory(url: trash.deletingLastPathComponent(), writable: true)
        guard from.volumeUUID == volume, try from.version(trash.lastPathComponent) == version else {
            throw FileOperationError.changed(trash)
        }
        try from.move(trash.lastPathComponent, to: original.lastPathComponent, expectedSource: version.identity, in: folder)
        try folder.sync()
        try from.sync()
        guard let restored = try folder.version(original.lastPathComponent), restored.matchesAfterRename(version) else {
            throw FileOperationError.unverified(original)
        }
        var result = self
        result.trash = nil
        result.version = restored
        return result
    }
}

extension FileOperations {
    /// Verify lazily at Undo, not on the interactive path after an Ingest.
    public func copyLocations(for jobID: UUID) throws -> [FileLocationReceipt] {
        guard let job = try journal.load(jobID), job.kind == .copy else { throw FileOperationError.invalidRecipe }
        return try job.items.compactMap { item in
            guard item.canUndoCopy else { return nil }
            try Task.checkCancellation()
            guard let proof = try item.completedCopyProof(includingReviewedOutput: false) else {
                throw FileOperationError.changed(item.destination)
            }
            let folder = try validatedDirectory(for: item)
            let version = try FileVersion.read(item.destination)
            try proof.revalidate()
            return FileLocationReceipt(original: item.destination, folder: folder, version: version)
        }
    }

    public func reverseLocations(_ receipts: [FileLocationReceipt],
                                 didMove: @Sendable (FileLocationReceipt) -> Void) throws -> [FileLocationReceipt] {
        guard !receipts.isEmpty else { throw FileOperationError.invalidRecipe }
        let lease = try journal.acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        try checkCaptureOneProtectionAvailable()
        for receipt in receipts {
            try Task.checkCancellation()
            let folder = try receipt.validate()
            try folder.checkCaptureOne()
            try checkCaptureOneSource(receipt.original, in: folder)
        }
        var updated: [FileLocationReceipt] = []
        for receipt in receipts {
            try Task.checkCancellation()
            let moved = try receipt.trash == nil ? receipt.moveToTrash() : receipt.restore()
            didMove(moved)
            updated.append(moved)
        }
        return updated
    }
}

extension FileJobItem {
    public var canUndoCopy: Bool {
        status == .complete && role != .rename && reviewedCopyOutput == nil && reviewedReplacement == nil
            && stageIdentity != nil && verifiedSHA256 != nil
    }
}
