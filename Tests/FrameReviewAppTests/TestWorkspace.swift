import CryptoKit
import Foundation
import Testing
import FrameReviewCore
@testable import FrameReviewApp

/// Review fixture changes using the same parent path and grouping as the original scan.
func scanTestCaptures(in folder: URL) async throws -> [PhotoCapture] {
    for try await batch in PhotoLibrary.scan(folder) where batch.isComplete { return batch.captures }
    throw CancellationError()
}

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
    readReviewMarkBatch: ReviewMarkBatchReader? = nil
) -> Workspace {
    let support = supportDirectory ?? FileManager.default.temporaryDirectory
        .appending(path: "FrameReview-Test-" + UUID().uuidString, directoryHint: .isDirectory)
    let workspace = Workspace(
        supportDirectory: support, defaults: defaults ?? testDefaults(for: support), metadataClock: metadataClock, folderScanner: folderScanner,
        transferFault: transferFault, folderAccess: folderAccess, metadataWriter: metadataWriter,
        embeddingMetadataWriter: embeddingMetadataWriter, readReviewMarkBatch: readReviewMarkBatch
    )
    workspace.reviewActivity.failureSound = {}
    workspace.reviewActivity.ingestChime = {}
    return workspace
}

/// Headless workspaces do not start the window and folder monitors.
@MainActor
func waitForJobProgress(_ workspace: Workspace, _ ids: Set<UUID>) async throws {
    workspace.monitorJobActivity()
    let deadline = ContinuousClock.now + .seconds(3)
    while !ids.isSubset(of: workspace.jobActivityClock.visibleIDs), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(ids.isSubset(of: workspace.jobActivityClock.visibleIDs))
}
