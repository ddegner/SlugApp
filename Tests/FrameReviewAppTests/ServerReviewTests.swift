import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ServerReviewTests {
    @Test(arguments: [ShortcutCommand.actualSize, .zoomToEye])
    func remoteZoomUsesTheRegisteredPreviewControlOnlyInPreview(command: ShortcutCommand) {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace)
        workspace.serverReview = server
        defer { server.stop() }
        var activations = 0
        workspace.reviewShortcutSurfaces.update(window: .preview, owner: UUID(), actions: [
            command: .init(isEnabled: true) { activations += 1 }
        ], acceptsTextEditingShortcuts: false)
        workspace.reviewCommandAction(command, surfaceMode: .grid).perform()
        #expect(activations == 0)
        workspace.reviewCommandAction(command, surfaceMode: .preview).perform()
        #expect(activations == 1)
    }

    @Test func serverUsesTheActiveReviewTabAndRestoresTheLocalFolder() throws {
        let workspace = testWorkspace()
        let local = ReviewTab(lease: FolderLease(testTemporaryDirectory))
        workspace.folderTabs.append(local)
        workspace.folderTabs.activate(local.id)
        let server = ServerReview(workspace: workspace)
        workspace.serverReview = server
        server.attach()
        #expect(!server.tab.canReviewPhotos)
        let file = RemoteFile(name: "A.jpg", kind: .raster, revision: "v1", bytes: 28, modified: .distantPast)
        let row = RemotePhoto(id: "one", files: [file], ambiguous: false)
        let listing = RemoteFolder(path: ["Set"], children: [], photos: [row], revision: "one")
        server.display(listing)
        let tab = try #require(workspace.activeTab)
        #expect(tab === server.tab && workspace.activeID == tab.id)
        #expect(tab.isRemote && tab.canReviewPhotos && !tab.isLoading && !tab.canWrite)
        #expect(tab.title == "Set")
        let first = try #require(tab.focused)
        #expect(first.filename == "A.jpg" && first.primary.url.scheme == "slug")
        let trail = FolderPathComponent.ancestors(of: tab.lease.url, serverName: "Archive-1")
        #expect(trail.map(\.title) == ["Archive-1", "Set"])
        #expect(trail.allSatisfy { $0.url.scheme == "slug" })
        #expect(workspace.photoToolTip(for: first, in: tab).accessibilityLabel.contains("read-only"))
        server.writable = true
        #expect(!workspace.photoToolTip(for: first, in: tab).accessibilityLabel.contains("read-only"))
        #expect(!tab.canWrite)
        #expect(workspace.tabs.map(\.id) == [local.id])
        tab.choose(first.id, in: .grid, gesture: .toggle)
        #expect(workspace.reviewCommandAction(.copyPhotos, surfaceMode: .grid).isEnabled)
        // A listing alone is not a worker capability advertisement.
        for command in [ShortcutCommand.moveToTrash, .rename, .exportPhotos, .revealInFinder, .copyToClipboard, .folderInfo, .renameFolder] {
            #expect(!workspace.reviewCommandAction(command, surfaceMode: .grid).isEnabled)
        }
        #expect(workspace.capturesForDragging(first).isEmpty)
        #expect(!workspace.canAcceptPhotoDrop)
        server.display(listing)
        #expect(tab.selection == [first.id])
        let sidecar = RemoteFile(name: "A.xmp", kind: .xmp, revision: "v2", bytes: 80, modified: .distantPast)
        var saved = RemoteResult(job: UUID())
        saved.complete = true
        saved.photos[row.id] = RemotePhoto(id: row.id, files: [file, sidecar], ambiguous: false)
        saved.saved = [sidecar.name]
        server.pending = saved.job
        server.finish(saved, action: .edit)
        #expect(tab.focused?.files.count == 2)
        #expect(tab.selection == [first.id])
        #expect(workspace.workspaceHistoryAction(.undo).isEnabled)
        server.changeCaption("unsent", keys: [first.id])
        #expect(!workspace.leaveSlugServer())
        #expect(workspace.activeTab === tab)
        server.discardDraft()
        #expect(workspace.leaveSlugServer())
        #expect(workspace.activeTab === local)
    }

    @Test func interruptedBatchReportsVerifiedFilesWithoutOfferingAnUnidentifiedUndo() {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace)
        defer { server.stop() }
        var receipt = RemoteResult(job: UUID())
        receipt.saved = ["A.xmp", "B.xmp"]
        receipt.uncertain = "C.xmp"
        server.pending = receipt.job
        server.finish(receipt, action: .edit)
        #expect(server.pending == nil)
        #expect(server.undo.isEmpty)
        #expect(server.unresolved != nil)
        #expect(server.message?.contains("2 files saved.") == true)
        #expect(server.message?.contains("1 unconfirmed save to C.xmp.") == true)
        #expect(server.message?.contains("Undo is unavailable") == true)
        #expect(workspace.reviewActivity.outcomes.contains { $0.id == receipt.job && $0.phase == .needsAttention })
    }

    @Test func gridAndPreviewKeepDifferentTargets() async throws {
        let workspace = testWorkspace()
        let server = ServerReview(workspace: workspace)
        defer { server.stop() }
        let tab = server.tab
        let photos = ["A", "B", "C"].map { name in
            let file = RemoteFile(name: name + ".jpg", kind: .raster, revision: name, bytes: 10, modified: .distantPast)
            let row = RemotePhoto(id: name, files: [file], ambiguous: false)
            return PhotoCapture.remote(row, id: name, directory: tab.lease.url)
        }
        tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:])
        tab.updateVisible(marks: [:], ratings: [:])
        tab.selection = ["A","B"]
        tab.inspect("C", in: .grid)
        #expect(server.targets == ["A","B"])
        #expect(tab.editingTargets(in: .preview).map(\.id) == ["C"])
        #expect(tab.selectedCaptures(in: .grid).map(\.id) == ["A","B"])
        server.changeCaption("A draft for C", keys: ["C"])
        tab.markDriveDisconnected()
        #expect(server.targets.isEmpty)
        #expect(!server.canEdit && !server.canNavigate)
        #expect(server.draftTargets == ["C"])
        #expect(server.caption == "A draft for C")
        #expect(await server.readyToQuit() == false)
        server.discardDraft()
        #expect(await server.readyToQuit())
    }
}
