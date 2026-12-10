import Foundation

public enum FileTransferAction: Equatable, Sendable {
    case copy, move
}

/// The directories whose identities must still match when a folder transfer commits.
public struct ReviewFolderTransfer: Equatable, Sendable {
    public let source: URL
    public let destination: URL
    public let action: FileTransferAction
    let sourceIdentity: FolderScanRootIdentity
    let sourceParentIdentity: FolderScanRootIdentity
    let destinationParentIdentity: FolderScanRootIdentity

    /// A cheap check for repeated drag updates. Committing still repeats the complete validation.
    public var isCurrent: Bool {
        FolderScanRootIdentity.identity(at: source) == sourceIdentity
            && FolderScanRootIdentity.identity(at: source.deletingLastPathComponent()) == sourceParentIdentity
            && FolderScanRootIdentity.identity(at: destination.deletingLastPathComponent()) == destinationParentIdentity
            && !FileManager.default.fileExists(atPath: destination.path)
    }
}
