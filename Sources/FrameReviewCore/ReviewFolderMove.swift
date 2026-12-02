import Foundation

/// The directories whose identities must still match when an exclusive folder move commits.
public struct ReviewFolderMove: Equatable, Sendable {
    public let source: URL
    public let destination: URL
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
