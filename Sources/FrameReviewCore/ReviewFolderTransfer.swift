import Foundation

public enum FileTransferAction: Codable, Equatable, Sendable {
    case copy, move
}

/// The directories whose identities must still match when a folder transfer commits.
public struct ReviewFolderTransfer: Codable, Equatable, Sendable {
    public let source: URL
    public let destination: URL
    public let action: FileTransferAction
    let sourceIdentity: FolderScanRootIdentity
    let sourceParentIdentity: FolderScanRootIdentity
    let destinationParentIdentity: FolderScanRootIdentity

    var isRename: Bool { sourceParentIdentity == destinationParentIdentity }

    var reversed: ReviewFolderTransfer {
        ReviewFolderTransfer(source: destination, destination: source, action: .move, sourceIdentity: sourceIdentity,
                             sourceParentIdentity: destinationParentIdentity, destinationParentIdentity: sourceParentIdentity)
    }

    /// A cheap check for repeated drag updates. Committing still repeats the complete validation.
    public var isCurrent: Bool {
        FolderScanRootIdentity.identity(at: source) == sourceIdentity
            && FolderScanRootIdentity.identity(at: source.deletingLastPathComponent()) == sourceParentIdentity
            && FolderScanRootIdentity.identity(at: destination.deletingLastPathComponent()) == destinationParentIdentity
            && !FileManager.default.fileExists(atPath: destination.path)
    }
}
