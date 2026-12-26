import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct FolderUndoAndRelocationTests {
    @Test func reversibleFolderTrashNeedsNoPromptAndUndoRestoresTheEntireTree() async throws {
        let root = try makeRoot()
        let files = FileManager.default
        let source = root.appending(path: "SlugTrash-\(UUID())", directoryHint: .isDirectory)
        let trash = try files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: root, create: false)
        defer {
            try? files.removeItem(at: trash.appending(path: source.lastPathComponent))
            try? files.removeItem(at: root)
        }
        let empty = source.appending(path: "Empty", directoryHint: .isDirectory)
        try files.createDirectory(at: empty, withIntermediateDirectories: true)
        let bytes = try makeJPEG()
        try bytes.write(to: source.appending(path: "Frame.JPG"))
        try Data([2]).write(to: source.appending(path: ".hidden"))
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let authorization = workspace.access.remember(FolderLease(root), asRecent: false)
        workspace.transferWorkflow.reservations = [:]
        let location = FolderBrowserLocation(reference: FolderReference(path: source.path, bookmark: nil),
                                             authorization: authorization)
        workspace.requestFolderMutation(.trash, at: location, in: .contactSheet)
        for _ in 0..<300 where workspace.jobOutcomes.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await workspace.dropTransferTask?.value
        #expect(workspace.folderActionPrompt == nil)
        let outcome = try #require(workspace.jobOutcomes.first)
        try #require(outcome.phase == .done, "\(outcome.message ?? outcome.headline)")
        #expect(!files.fileExists(atPath: source.path))
        #expect(workspace.reviewUndoHistory.next(.undo)?.id == outcome.id)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: source.appending(path: "Frame.JPG")) == bytes)
        #expect(try Data(contentsOf: source.appending(path: ".hidden")) == Data([2]))
        #expect(try files.contentsOfDirectory(atPath: empty.path).isEmpty)
    }

    @Test func failedWriteInAClosedFolderBlocksBothCopyAndMutationUntilVerified() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Shoot", directoryHint: .isDirectory)
        let sibling = root.appending(path: "Shoot 2", directoryHint: .isDirectory)
        for folder in [source, sibling] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let photo = source.appending(path: "Frame.JPG")
        try makeJPEG().write(to: photo)
        let id = PhotoCapture.fileID(photo)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        workspace.transferWorkflow.reservations = [:]
        let patch = XMPPatch(rating: .set(4))
        workspace.marksStore.recordWrite(patch, for: id, files: [(photo, .failed)])
        #expect(workspace.folderMutationBlock(for: [sibling]) == nil)
        #expect(workspace.folderMutationBlock(for: [source]) != nil)
        #expect(throws: HandoffAdmissionError.self) { try workspace.reserveFolderSnapshot([source]) }
        #expect(workspace.transferWorkflow.snapshotRoots.isEmpty)
        workspace.marksStore.recordWrite(patch, for: id, files: [(photo, .verified)])
        #expect(workspace.folderMutationBlock(for: [source]) == nil)
        try workspace.reserveFolderSnapshot([source])
        #expect(workspace.transferWorkflow.snapshotRoots == [source])
    }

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
        #expect(workspace.marksStore.beginWrite(capture.id))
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
        workspace.marksStore.setLocalMark(LocalMark(picked: true, usesStemID: false), for: jpgCapture.id)
        workspace.saveTagChanges()
        await workspace.writeTask?.value
        #expect(workspace.marksStore.entry(for: jpgCapture.id).isTagged)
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

    @Test func folderDropChecksDestinationSpellingAndPreservesUndoWhenALaterMoveFails() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "One/Selects", directoryHint: .isDirectory)
        let second = root.appending(path: "Two/Outtakes", directoryHint: .isDirectory)
        let sameSpelling = root.appending(path: "Two/selects", directoryHint: .isDirectory)
        let dest = root.appending(path: "Dest", directoryHint: .isDirectory)
        for folder in [first, second, sameSpelling, dest] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data([1]).write(to: first.appending(path: "A.JPG"))
        try Data([2]).write(to: second.appending(path: "B.JPG"))
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        _ = workspace.access.authorize(root)
        workspace.transferWorkflow.reservations = [:]
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: dest)
        #expect((workspace.previewFolderDrop([first, sameSpelling], into: dest) != nil) == caseSensitive)
        let drop = try #require(workspace.previewFolderDrop([first, second], into: dest))
        try #require(workspace.transferDroppedFolders(drop))
        try FileManager.default.createDirectory(at: dest.appending(path: "Outtakes"), withIntermediateDirectories: false)
        await workspace.dropTransferTask?.value
        #expect(workspace.displayedJobStatus?.phase == .failed)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(try Data(contentsOf: dest.appending(path: "Selects/A.JPG")) == Data([1]))
        #expect(try Data(contentsOf: second.appending(path: "B.JPG")) == Data([2]))
        #expect(workspace.displayedJobStatus?.message?.hasPrefix("1 of 2 folders moved.") == true)
        try #require(workspace.reviewUndoHistory.next(.undo)?.name == "Completed Changes")
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: first.appending(path: "A.JPG")) == Data([1]))
        #expect(!FileManager.default.fileExists(atPath: dest.appending(path: "Selects").path))
    }

    @Test(arguments: [false, true])
    func copyFailureAccountsForEveryFolderAndOnlyUndoesVerifiedCopies(relaunch: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let files = FileManager.default
        let folders = ["A", "B", "C"].map { root.appending(path: $0, directoryHint: .isDirectory) }
        let dest = root.appending(path: "Dest", directoryHint: .isDirectory)
        for folder in folders + [dest] { try files.createDirectory(at: folder, withIntermediateDirectories: false) }
        for (i, folder) in folders.enumerated() { try Data([UInt8(i)]).write(to: folder.appending(path: "Frame.JPG")) }
        let original = testWorkspace(supportDirectory: support)
        _ = original.access.authorize(root)
        original.transferWorkflow.reservations = [:]
        let drop = try #require(original.previewFolderDrop(folders, into: dest, action: .copy))
        let workspace: Workspace
        let jobID: UUID
        let collision = dest.appending(path: "B", directoryHint: .isDirectory)
        if relaunch {
            let worker = try #require(original.operations)
            jobID = UUID()
            try files.createDirectory(at: collision, withIntermediateDirectories: false)
            let job = try await worker.performFolderJob(id: jobID, requests: drop.transfers.map(FolderRequest.transfer))
            #expect(job.items.map(\.outcome) == [.verified, .failed, .unattempted])
            // Reopen after the worker finished, before Activity received the result.
            workspace = testWorkspace(supportDirectory: support)
            workspace.refreshHistory(recoveringBatches: true)
            await workspace.historyTask?.value
        } else {
            workspace = original
            try #require(workspace.transferDroppedFolders(drop))
            jobID = try #require(workspace.dropJobStatus?.id)
            try files.createDirectory(at: collision, withIntermediateDirectories: false)
            await workspace.dropTransferTask?.value
        }
        let status = try #require(workspace.jobOutcomes.first { $0.id == jobID })
        #expect(status.phase == .failed)
        #expect(status.message?.hasPrefix("1 of 3 folders copied. 1 failed, 1 unattempted.") == true)
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: jobID))
        #expect(log.entries.filter { $0.step == "Failed" }.count == 1)
        for outcome in ["done", "failed", "unattempted"] {
            #expect(log.entries.filter { $0.step == "Copy Folders · " + outcome }.count == 1)
        }
        let copied = dest.appending(path: "A/Frame.JPG")
        #expect(try Data(contentsOf: copied) == Data([0]))
        #expect(!files.fileExists(atPath: dest.appending(path: "C").path))
        if relaunch {
            #expect(workspace.reviewUndoHistory.next(.undo) == nil)
            #expect(workspace.reviewUndoHistory.next(.redo) == nil)
            #expect(try await workspace.operations?.recoverFolderJobs().isEmpty == true)
            return
        }
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "Completed Changes")
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(!files.fileExists(atPath: copied.path))
        #expect(files.fileExists(atPath: collision.path))
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: copied) == Data([0]))
        #expect(try files.contentsOfDirectory(atPath: collision.path).isEmpty)
        #expect(!files.fileExists(atPath: dest.appending(path: "C").path))
        for (i, folder) in folders.enumerated() {
            #expect(try Data(contentsOf: folder.appending(path: "Frame.JPG")) == Data([UInt8(i)]))
        }
        let worker = try #require(workspace.operations)
        #expect(try await worker.recoverFolderJobs().isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func savedRecursiveSelectionFollowsChildRenameAfterReopening(browser: Bool, replaced: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let parent = root.appending(path: "Shoot", directoryHint: .isDirectory)
        let child = parent.appending(path: "Intake", directoryHint: .isDirectory)
        let moved = parent.appending(path: "Final", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try makeJPEG().write(to: child.appending(path: "Frame.JPG"))
        let workspace = testWorkspace(supportDirectory: support)
        _ = workspace.access.authorize(root)
        workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(parent))])
        let first = try #require(workspace.activeTab)
        await first.scanTask?.value
        workspace.setFolderIncludesSubfolders(true, at: parent)
        await first.scanTask?.value
        let capture = try #require(first.visible.first)
        first.selection = [capture.id]
        first.focus = capture.id
        first.scope = .selected
        workspace.changeFilters()
        if browser { workspace.releaseFolderBrowserContext(first, clearsBrowserLocation: false) }
        else { workspace.close(first) }
        await workspace.flushReviewSessions()?.value
        workspace.openDroppedFolders([try #require(FolderLease.droppedFolder(child))])
        let childTab = try #require(workspace.activeTab)
        await childTab.scanTask?.value
        await workspace.historyTask?.value
        workspace.renameFolderInline(childTab, name: "Final")
        for _ in 0..<300 {
            if childTab.lease.url.lastPathComponent == "Final" || workspace.displayedJobStatus?.phase == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await childTab.scanTask?.value
        try #require(FileManager.default.fileExists(atPath: moved.appending(path: "Frame.JPG").path))
        workspace.close(childTab)
        await workspace.flushReviewSessions()?.value
        await workspace.writeTask?.value
        if replaced {
            try Data([9, 9]).write(to: moved.appending(path: "Frame.JPG"), options: .atomic)
        }
        let reopened = browser ? workspace : testWorkspace(supportDirectory: support)
        try #require((reopened.browser.snapshot(for: parent) != nil) == browser)
        reopened.openDroppedFolders([try #require(FolderLease.droppedFolder(parent))])
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        await restored.scanTask?.value
        #expect(restored.includesSubfolders)
        #expect(restored.scope == .selected)
        #expect(restored.captures.count == 1)
        #expect(restored.visible.map(\.filename) == (replaced ? [] : ["Frame.JPG"]))
        #expect(restored.selection == (replaced ? [] : Set(restored.captures.map(\.id))))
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
