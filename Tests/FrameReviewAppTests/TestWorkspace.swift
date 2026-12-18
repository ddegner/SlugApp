import CryptoKit
import Foundation
import FrameReviewCore
@testable import FrameReviewApp

/// Stable for a fixture's support directory so reopen tests share only their own settings.
func testDefaults(for support: URL) -> UserDefaults {
    let key = SHA256.hash(data: Data(support.standardizedFileURL.path.utf8))
        .map { String(format: "%02x", $0) }.joined()
    return UserDefaults(suiteName: "com.degner.framereview.tests." + key)!
}

@MainActor
func testWorkspace(
    supportDirectory: URL? = nil,
    defaults: UserDefaults? = nil,
    metadataClock: ReviewDebounceClock = .continuous,
    folderScanner: Workspace.FolderScanner? = nil,
    transferFault: @escaping FileOperations.FaultInjection = { _, _ in },
    folderAccess: FolderAccess? = nil,
    metadataWriter: XMPStore = XMPStore(),
    embeddingMetadataWriter: XMPStore = XMPStore(qos: .utility),
    readReviewMarkBatch: ReviewMarkBatchReader? = nil,
    metadataProgressDelay: Duration = .milliseconds(500)
) -> Workspace {
    let support = supportDirectory ?? FileManager.default.temporaryDirectory
        .appending(path: "FrameReview-Test-" + UUID().uuidString, directoryHint: .isDirectory)
    let workspace = Workspace(
        supportDirectory: support, defaults: defaults ?? testDefaults(for: support), metadataClock: metadataClock, folderScanner: folderScanner,
        transferFault: transferFault, folderAccess: folderAccess, metadataWriter: metadataWriter,
        embeddingMetadataWriter: embeddingMetadataWriter, readReviewMarkBatch: readReviewMarkBatch,
        metadataProgressDelay: metadataProgressDelay
    )
    workspace.reviewActivity.failureSound = {}
    workspace.reviewActivity.ingestChime = {}
    return workspace
}
