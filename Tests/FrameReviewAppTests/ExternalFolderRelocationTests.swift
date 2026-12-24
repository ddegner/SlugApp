import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor @Suite(.serialized)
struct ExternalFolderRelocationTests {
    @Test func externalRootRenamePreservesIdentityHistorySnapshotsAndInactiveSuspension() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.folder("Original", photos: ["Root.JPG"])
        let first = try fixture.folder("Original/First", photos: ["First.JPG"])
        let second = try fixture.folder("Original/Second", photos: ["Second.JPG"])
        let workspace = fixture.workspace()
        defer { close(workspace) }
        workspace.addTab(FolderLease(original))
        await settle(workspace)
        let root = try #require(workspace.sidebarRoots.roots.first)
        workspace.openSidebarRoot(root, selectionPath: first.path)
        await settle(workspace)
        let firstContext = try #require(workspace.activeTab)
        let selected = try #require(firstContext.captures.first)
        workspace.select(selected.id)
        firstContext.reference = selected.id
        firstContext.contactSheetViewportY = 155
        workspace.openSidebarRoot(root, selectionPath: second.path)
        await settle(workspace)
        let secondContext = try #require(workspace.activeTab)
        let moved = fixture.root.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: moved)

        workspace.openSidebarRoot(root, selectionPath: first.path)
        await settle(workspace)
        #expect(workspace.browser.error == nil)
        #expect(workspace.sidebarRoots.roots.map(\.id) == [root.id])
        #expect(workspace.sidebarRoots.roots.first?.path == moved.path)
        #expect(workspace.activeTab === firstContext)
        #expect(workspace.browser.current?.reference.path == moved.appending(path: "First").path)
        #expect(workspace.browser.backHistory.map { $0.reference.path } == [moved.path, moved.appending(path: "First").path, moved.appending(path: "Second").path])
        #expect(workspace.browser.preferredSelection == .folders(rootID: root.id, path: moved.appending(path: "First").path))
        #expect(firstContext.focused?.filename == "First.JPG" && firstContext.pinned?.filename == "First.JPG")
        #expect(firstContext.selection == [try #require(firstContext.captures.first).id])
        #expect(firstContext.contactSheetViewportY == 155)
        #expect(secondContext.lease.url.path == moved.appending(path: "Second").path)
        #expect(secondContext.watcher == nil && secondContext.scanTask == nil)
        #expect(workspace.sidebarRoots.expandedPaths(in: root.disclosureKey).contains(moved.path))
        #expect(SidebarRootStore(defaults: fixture.defaults).roots.first?.id == root.id)
        #expect(FolderBrowserState(defaults: fixture.defaults).lastLocation?.reference.path == moved.appending(path: "First").path)

        // Fresh grants also support a second Finder rename, including old history bookmarks.
        let again = fixture.root.appending(path: "Again", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: moved, to: again)
        workspace.navigateFolderBack()
        await settle(workspace)
        #expect(workspace.browser.error == nil)
        #expect(workspace.browser.current?.reference.path == again.appending(path: "Second").path)
        #expect(workspace.sidebarRoots.roots.map(\.id) == [root.id])
        #expect(workspace.sidebarRoots.roots.first?.path == again.path)
    }

    @Test(arguments: [false, true])
    func launchFollowsMovedBookmarkWithoutRecreatingRemovedRoots(removeRoot: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.folder("Original", photos: ["Root.JPG"])
        let child = try fixture.folder("Original/Child", photos: ["Child.JPG"])
        let first = fixture.workspace()
        defer { close(first) }
        first.addTab(FolderLease(original))
        await settle(first)
        let root = try #require(first.sidebarRoots.roots.first)
        first.openSidebarRoot(root, selectionPath: child.path)
        await settle(first)
        if removeRoot { first.removeSidebarRoot(root.id) }
        if let task = first.flushReviewSessions() { await task.value }
        let moved = fixture.root.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: moved)

        let restored = fixture.workspace()
        defer { close(restored) }
        restored.restoreFolderBrowserIfNeeded()
        await settle(restored)
        #expect(restored.browser.error == nil)
        #expect(restored.activeTab?.captures.map(\.filename) == ["Child.JPG"])
        #expect(restored.browser.current?.reference.path == moved.appending(path: "Child").path)
        #expect(restored.browser.backHistory.isEmpty && restored.browser.forwardHistory.isEmpty)
        #expect(restored.sidebarRoots.roots.map(\.id) == (removeRoot ? [] : [root.id]))
        #expect(restored.sidebarRoots.roots.first?.path == (removeRoot ? nil : moved.path))
        #expect(FolderBrowserState(defaults: fixture.defaults).lastLocation?.reference.path == moved.appending(path: "Child").path)
    }

    @Test func movedDraftCanStillBeSavedAndUnrelatedBookmarksCannotRelocateFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.folder("Original", photos: ["Photo.JPG"])
        let unrelated = try fixture.folder("Unrelated")
        let workspace = fixture.workspace()
        defer { close(workspace) }
        workspace.addTab(FolderLease(original))
        await settle(workspace)
        let root = try #require(workspace.sidebarRoots.roots.first)
        let capture = try #require(workspace.activeTab?.focused)
        workspace.updateMetadata(capture) { $0.caption = "Keep the edit through Finder rename" }
        #expect(workspace.drafts[capture.id]?.isDirty == true)
        let moved = fixture.root.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: moved)
        #expect(FolderAccess.reconnectSelection(moved, matches: root.reference))
        #expect(!FolderAccess.reconnectSelection(unrelated, matches: root.reference))
        let wrong = FolderReference(path: original.path, bookmark: try FolderLease(unrelated).bookmarkData())
        #expect(!FolderAccess.reconnectSelection(unrelated, matches: wrong))
        await #expect(throws: (any Error).self) { try await FolderAccess(defaults: fixture.defaults).openBrowserFolder(wrong) }
        await #expect(throws: (any Error).self) { try await FolderAccess(defaults: fixture.defaults).open(root.reference) }

        workspace.openSidebarRoot(root)
        await settle(workspace)
        let current = try #require(workspace.activeTab?.focused)
        #expect(current.primary.url.deletingLastPathComponent().standardizedFileURL.path == moved.path)
        #expect(workspace.drafts[capture.id] == nil)
        #expect(workspace.drafts[current.id]?.value.caption == "Keep the edit through Finder rename")
        #expect(workspace.drafts[current.id]?.source == current.primary)
        #expect(workspace.canWriteMetadata(for: current, in: try #require(workspace.activeTab)))
        workspace.saveMetadata(current)
        await workspace.metadataSaves.write(for: current.id)?.value
        await settle(workspace)
        #expect(workspace.marksStore.entry(for: current.id).error == nil)
        #expect(workspace.drafts[current.id]?.isDirty != true)
        let sidecar = moved.appending(path: "Photo.JPG.xmp")
        #expect(current.sidecar.standardizedFileURL == sidecar.standardizedFileURL)
        let saved = try await workspace.metadata.read(sidecar)
        #expect(saved.metadata.caption == "Keep the edit through Finder rename")
        #expect(!FileManager.default.fileExists(atPath: moved.appending(path: "Photo.xmp").path))
    }

    private func settle(_ workspace: Workspace) async {
        await workspace.sidebarFolderTask?.value
        for tab in workspace.tabs {
            while let scan = tab.scanTask { await scan.value }
            await tab.allRatingsTask?.value
            await tab.dateTask?.value
        }
        await workspace.focusedMetadataTask?.value
    }

    private func close(_ workspace: Workspace) {
        workspace.cancelSidebarFolderOpen()
        for tab in workspace.tabs { workspace.close(tab) }
    }

    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let domain: String
        init() throws {
            let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "FrameReview-ExternalMove-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = "FrameReview.ExternalMove.\(UUID())"
            defaults = try #require(UserDefaults(suiteName: domain))
        }
        func folder(_ path: String, photos: [String] = []) throws -> URL {
            let folder = root.appending(path: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in photos {
                let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                let destination = try #require(CGImageDestinationCreateWithURL(folder.appending(path: name) as CFURL,
                    UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
                try #require(CGImageDestinationFinalize(destination))
            }
            return folder.standardizedFileURL
        }
        @MainActor func workspace() -> Workspace {
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), defaults: defaults,
                                          folderAccess: FolderAccess(defaults: defaults))
            workspace.transferWorkflow.reservations = [:]
            workspace.preferences.metadataWriteMode = .sidecar
            return workspace
        }
        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
