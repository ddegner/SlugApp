import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct FolderUndoAndRelocationTests {
    @Test func dirtyDraftAndPendingWriteBlockFolderUndoAndKeepEntryForRetry() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let source = root.appending(path: "MixedCaseFolder", directoryHint: .isDirectory)
        let destination = root.appending(path: "Archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let photo = source.appending(path: "Frame.JPG")
        try makeJPEG().write(to: photo)

        let workspace = testWorkspace(supportDirectory: support)
        _ = workspace.access.authorize(root)
        workspace.transferWorkflow.reservations = [:]
        workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(source))])
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.historyTask?.value
        await workspace.focusedMetadataTask?.value

        let moved = destination.appending(path: "MixedCaseFolder", directoryHint: .isDirectory)
        let drop = try #require(workspace.previewFolderDrop([source], into: destination))
        #expect(workspace.transferDroppedFolders(drop))
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value

        let capture = try #require(tab.captures.first)
        #expect(tab.lease.url.lastPathComponent == "MixedCaseFolder")
        #expect(FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))

        // 1. Dirty draft blocks folder Undo while leaving the folder and Undo entry intact.
        workspace.updateMetadata(capture) { $0.caption = "Unsaved caption" }
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))
        #expect(!FileManager.default.fileExists(atPath: source.appending(path: "Frame.JPG").path))
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "folder move")

        // 2. Pending write also blocks folder Undo while preserving the entry for retry.
        workspace.setMetadataDraft(nil, for: capture.id)
        let token = workspace.marksStore.beginWrite(capture.id)
        #expect(token.inserted)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "folder move")

        // 3. Clearing the temporary conflict allows Undo and Redo to retry and succeed.
        workspace.marksStore.endWrite(capture.id)
        await workspace.focusedMetadataTask?.value
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.reviewStatusMessage.text == "Undid folder move")
        #expect(FileManager.default.fileExists(atPath: source.appending(path: "Frame.JPG").path))
        #expect(!FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))
        #expect(workspace.reviewUndoHistory.next(.redo)?.name == "folder move")

        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.reviewStatusMessage.text == "Redid folder move")
        #expect(FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))
    }

    @Test func ambiguousCollisionPickFollowsExactFileAcrossCloseMoveAndReopen() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let source = root.appending(path: "Colliding", directoryHint: .isDirectory)
        let destination = root.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let jpg = source.appending(path: "Pair.JPG")
        let jpeg = source.appending(path: "Pair.JPEG")
        try makeJPEG().write(to: jpg)
        try makeJPEG().write(to: jpeg)

        let workspace = testWorkspace(supportDirectory: support)
        _ = workspace.access.authorize(root)
        workspace.transferWorkflow.reservations = [:]
        workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(source))])
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        await workspace.historyTask?.value

        let jpgCapture = try #require(tab.captures.first { $0.filename == "Pair.JPG" })
        let jpegCapture = try #require(tab.captures.first { $0.filename == "Pair.JPEG" })
        #expect(jpgCapture.id.hasPrefix("ambiguous-file:"))
        #expect(jpegCapture.id.hasPrefix("ambiguous-file:"))
        #expect(jpgCapture.id != jpegCapture.id)

        tab.focus = jpgCapture.id
        tab.selection = [jpgCapture.id]
        workspace.setReviewTag(true, surfaceMode: .grid)
        await workspace.writeTask?.value
        #expect(workspace.marksStore.entry(for: jpgCapture.id).localMark?.picked == true)
        #expect(workspace.marksStore.entry(for: jpegCapture.id).localMark?.picked != true)

        workspace.close(tab)
        let drop = try #require(workspace.previewFolderDrop([source], into: destination))
        #expect(workspace.transferDroppedFolders(drop))
        await workspace.dropTransferTask?.value

        let moved = destination.appending(path: "Colliding", directoryHint: .isDirectory)
        workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(moved))])
        let reopened = try #require(workspace.activeTab)
        defer { workspace.close(reopened) }
        await reopened.scanTask?.value

        let movedJPG = try #require(reopened.captures.first { $0.filename == "Pair.JPG" })
        let movedJPEG = try #require(reopened.captures.first { $0.filename == "Pair.JPEG" })
        #expect(workspace.marksStore.entry(for: movedJPG.id).localMark?.picked == true)
        #expect(workspace.marksStore.entry(for: movedJPEG.id).localMark?.picked != true)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "FrameReview-FolderUndo-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makeJPEG() throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                             bytesPerRow: 8, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
