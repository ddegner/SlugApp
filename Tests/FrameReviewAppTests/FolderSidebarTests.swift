import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct FolderSidebarTests {
    @Test func reconnectKeepsTheSameTabAndItsFilteredReviewState() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let folder = try fixture.makeFolder("Card One")
        let decoy = try fixture.makeFolder("Card Two")
        try Data([1]).write(to: folder.appending(path: "Focus.JPG"))
        try Data([2]).write(to: folder.appending(path: "Reference.JPG"))
        workspace.completeSidebarFolderReconnect(folder, at: folder.path)
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        let focused = try #require(tab.captures.first { $0.filename == "Focus.JPG" })
        let reference = try #require(tab.captures.first { $0.filename == "Reference.JPG" })
        tab.selection = [focused.id, reference.id]
        tab.focus = focused.id
        tab.reference = reference.id
        workspace.setFilenameQuery("Focus", in: tab)
        let previousLease = tab.lease

        let offline = fixture.root.appending(path: "Offline", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: folder, to: offline)
        workspace.scan(tab)
        await tab.scanTask?.value
        #expect(workspace.isSidebarFolderUnavailable(tab))
        #expect(tab.focused == nil)
        #expect(tab.pinned == nil)
        #expect(workspace.currentSelection.isEmpty)

        workspace.completeSidebarFolderReconnect(decoy, at: folder.path)
        #expect(workspace.folderReconnectProblems[folder.path] != nil)
        #expect(workspace.notice == nil)
        #expect(workspace.recents.map(\.path) == [folder.path])
        #expect(tab.lease === previousLease)

        try FileManager.default.moveItem(at: offline, to: folder)
        workspace.completeSidebarFolderReconnect(folder, at: folder.path)
        await tab.scanTask?.value
        await tab.scanTask?.value
        #expect(workspace.tabs.map(\.id) == [tab.id])
        #expect(workspace.activeTab === tab)
        #expect(tab.lease !== previousLease)
        #expect(tab.selection == [focused.id, reference.id])
        #expect(tab.focused?.id == focused.id)
        #expect(tab.pinned?.id == reference.id)
        #expect(tab.visible.map(\.id) == [focused.id])
        #expect(!workspace.isSidebarFolderUnavailable(tab))
    }

    @Test func openingSavedFolderWithInvalidBookmarkDoesNotInterruptCurrentReview() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let current = try fixture.makeFolder("Current")
        let favorite = try fixture.makeFolder("Favorite")
        workspace.addTab(FolderLease(current))
        let first = try #require(workspace.activeTab)
        let invalid = FolderReference(path: favorite.path, bookmark: Data([0, 1, 2]))

        workspace.openSidebarFolder(invalid)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === first)
        #expect(workspace.folderReconnectProblems[favorite.path] != nil)
        #expect(workspace.notice == nil)

        workspace.setFolderFavorite(true, at: favorite)
        workspace.setFolderFavorite(true, at: favorite)
        #expect(workspace.favorites.map(\.path) == [favorite.path])
        workspace.openSidebarFolder(FolderReference(path: favorite.path, bookmark: nil))
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab?.lease.url.path == favorite.path)
        #expect(workspace.folderReconnectProblems[favorite.path] == nil)
        workspace.addTab(FolderLease(URL(filePath: favorite.path, directoryHint: .notDirectory)), reauthorizing: true)
        #expect(workspace.tabs.count == 2)
        workspace.setFolderFavorite(false, at: favorite)
        #expect(workspace.favorites.isEmpty)
    }

    @Test func clearingFiltersKeepsSortSelectionAndPinnedFrame() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let folder = try fixture.makeFolder("Filters")
        try Data([1]).write(to: folder.appending(path: "A.JPG"))
        try Data([2]).write(to: folder.appending(path: "B.JPG"))
        workspace.addTab(FolderLease(folder))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        let first = try #require(tab.captures.first)
        let second = try #require(tab.captures.last)
        tab.selection = [first.id, second.id]
        tab.reference = second.id
        tab.focus = first.id
        tab.reverse = true
        tab.scope = .selected
        workspace.ratings[first.id] = 4
        workspace.portableLabels[first.id] = LocalLabel.amber.title
        workspace.knownLabelIDs.insert(first.id)
        tab.enabledRatings = Set(3...5)
        tab.enabledColors = [.amber]
        tab.showsFilenameFind = true
        workspace.setFilenameQuery("A", in: tab)
        #expect(tab.visible.map(\.id) == [first.id])
        #expect(tab.filterSummary == "Selected · 3 Stars, 4 Stars, 5 Stars · \(LocalLabel.amber.title) · “A”")
        let generation = tab.layoutGeneration

        workspace.clearReviewFilters(in: tab)

        #expect(tab.filterSummary == nil)
        #expect(!tab.showsFilenameFind)
        #expect(tab.layoutGeneration == generation + 1)
        #expect(tab.visible.map(\.id) == [second.id, first.id])
        #expect(tab.selection == [first.id, second.id])
        #expect(tab.focused?.id == first.id)
        #expect(tab.pinned?.id == second.id)
    }

    @Test func aWhitespaceOnlySavedQueryDoesNotReopenFind() throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let folder = try fixture.makeFolder("Saved Session")
        let saved = SavedReviewSession(folderPath: folder.path, scope: .all, sort: .filename, reverse: false,
                                       enabledRatings: ReviewTab.allRatings, enabledColors: ReviewTab.allColors,
                                       query: " \n\t ", position: nil, selectedIDs: nil)
        let tab = ReviewTab(lease: FolderLease(folder), session: saved)
        #expect(tab.filenameQuery.isEmpty)
        #expect(tab.filterSummary == nil)
        #expect(!tab.showsFilenameFind)
    }

    @MainActor private struct FolderFixture {
        let root: URL
        let workspace: Workspace
        let defaults: UserDefaults
        let defaultsDomain: String

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defaultsDomain = "FrameReviewSidebar.\(root.lastPathComponent)"
            defaults = try #require(UserDefaults(suiteName: defaultsDomain))
            workspace = Workspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
        }

        func makeFolder(_ parent: String) throws -> URL {
            let folder = root.appending(path: parent).appending(path: "To Edit", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func remove() {
            for tab in workspace.tabs { workspace.close(tab) }
            defaults.removePersistentDomain(forName: defaultsDomain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
