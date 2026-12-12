import Foundation
import Observation
import SwiftUI
import Testing
import os
@testable import FrameReviewApp

@MainActor
struct FolderSidebarTests {
    @Test func legacySectionOrderKeepsOpenAndFavoritesWithoutShowingBrowse() {
        #expect(FolderSidebarView.visibleSections(storedOrder: "browse,favorites,open,browse") == [.favorites, .open])
        #expect(FolderSidebarView.visibleSections(storedOrder: "browse,unknown") == [.open, .favorites])
    }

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
        workspace.setFilenameQuery("Focus", in: tab)
        tab.selection = [focused.id, reference.id]
        tab.focus = focused.id
        tab.reference = reference.id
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

    @Test func sidebarObservesBookmarkRenewalAndOnlyTheListsThatChanged() throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let url = try fixture.makeFolder("Favorites")
        let recentChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = workspace.recents
        } onChange: {
            recentChanged.withLock { $0 = true }
        }
        workspace.access.setFavorite(true, at: url)
        let original = try #require(workspace.favorites.first)
        let favoriteChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = workspace.favorites
        } onChange: {
            favoriteChanged.withLock { $0 = true }
        }

        workspace.access.refreshSavedBookmark(original, at: original.path, bookmark: nil)
        #expect(!favoriteChanged.withLock { $0 })
        let bookmark = Data([1, 2, 3])
        workspace.access.refreshSavedBookmark(original, at: original.path, bookmark: bookmark)
        #expect(favoriteChanged.withLock { $0 })
        #expect(workspace.favorites == [FolderReference(path: original.path, bookmark: bookmark)])
        #expect(workspace.favorites == FolderAccess(defaults: fixture.defaults).favorites)
        #expect(!recentChanged.withLock { $0 })

        workspace.access.remember(FolderLease(url), asRecent: true)
        #expect(recentChanged.withLock { $0 })
        #expect(workspace.recents.map(\.path) == [original.path])
        #expect(workspace.recents == FolderAccess(defaults: fixture.defaults).recent)
    }

    @Test func browsingAnIngestRootOpensOnlyTheChosenChild() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let folder = try fixture.makeFolder("Incoming")
        let first = folder.appending(path: "Ingest 2", directoryHint: .isDirectory)
        let second = folder.appending(path: "Ingest 10", directoryHint: .isDirectory)
        let outside = try fixture.makeFolder("Outside")
        for directory in [second, first, folder.appending(path: ".Hidden", directoryHint: .isDirectory)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        try Data([1]).write(to: first.appending(path: "A.JPG"))
        try Data([1]).write(to: folder.appending(path: "Loose.JPG"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "Link"), withDestinationURL: outside)
        workspace.access.addBrowseFolder(FolderLease(folder))
        let root = try #require(workspace.browseFolders.first)

        let children = try await workspace.browseFolderChildren(root, within: root)
        #expect(children.map(\.name) == ["Ingest 2", "Ingest 10"])
        #expect(workspace.tabs.isEmpty)
        #expect(workspace.recents.isEmpty)

        workspace.openSidebarFolder(try #require(children.first), within: root)
        await workspace.sidebarFolderTask?.value
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        #expect(tab.lease.url.path == first.path)
        #expect(tab.captures.map(\.filename) == ["A.JPG"])
        #expect(workspace.recents.map(\.path) == [first.path])

        let outsideReference = FolderReference(path: outside.path, bookmark: nil)
        workspace.openSidebarFolder(outsideReference, within: root)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === tab)
        #expect(workspace.tabs.count == 1)
    }

    @Test func anOpenFolderCanDiscloseAndBrowseItsChildWithoutAnotherRoot() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let root = try fixture.makeFolder("Shoot")
        let child = root.appending(path: "Selects", directoryHint: .isDirectory)
        let outside = try fixture.makeFolder("Outside")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appending(path: "Parent.JPG"))
        try Data([1]).write(to: child.appending(path: "Child.JPG"))
        workspace.addTab(FolderLease(root))
        let parent = try #require(workspace.activeTab)
        await parent.scanTask?.value
        #expect(workspace.listsSidebarChildren(in: parent))
        #expect(workspace.browseFolders.isEmpty)

        var listed: [FolderReference] = []
        for try await children in workspace.openFolderChildrenUpdates(parent.lease) {
            listed = children
            break
        }
        let reference = try #require(listed.first)
        #expect(listed.map { $0.url.standardizedFileURL.path } == [child.standardizedFileURL.path])
        workspace.openSidebarChild(FolderReference(path: outside.path, bookmark: nil), of: parent)
        #expect(workspace.sidebarFolderTask == nil)

        workspace.openSidebarChild(reference, of: parent)
        await workspace.sidebarFolderTask?.value
        let opened = try #require(workspace.activeTab)
        await opened.scanTask?.value
        #expect(workspace.tabs.map(\.id) == [parent.id, opened.id])
        #expect(workspace.sidebarRoots.roots.map(\.path) == [root.standardizedFileURL.path])
        #expect(opened.lease.url.path == child.path)
        #expect(parent.captures.map(\.filename) == ["Parent.JPG"])
        #expect(opened.captures.map(\.filename) == ["Child.JPG"])

        workspace.activate(parent)
        workspace.openSidebarChild(reference, of: parent)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === opened)
        #expect(workspace.tabs.count == 2)

        workspace.setFolderIncludesSubfolders(true, at: root)
        #expect(workspace.listsSidebarChildren(in: parent))
        await parent.scanTask?.value
    }

    @Test func reorderingFolderRowsPreservesActiveTabAndSavedOrder() throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let first = try fixture.makeFolder("First")
        let second = try fixture.makeFolder("Second")
        for folder in [first, second] {
            workspace.access.addBrowseFolder(FolderLease(folder))
            workspace.setFolderFavorite(true, at: folder)
            workspace.addTab(FolderLease(folder))
        }
        let firstTab = try #require(workspace.tabs.first)
        let active = try #require(workspace.activeTab)
        let favorites = workspace.favorites.map(\.path)
        let browseRoots = workspace.browseFolders.map(\.path)

        workspace.moveOpenFolders([active.id], before: firstTab.id)
        workspace.moveFavorites([try #require(favorites.last)], before: favorites.first)
        workspace.moveBrowseFolders([try #require(browseRoots.last)], before: browseRoots.first)

        #expect(workspace.activeTab === active)
        #expect(workspace.tabs.map(\.id) == [active.id, firstTab.id])
        let restored = FolderAccess(defaults: fixture.defaults)
        #expect(restored.favorites.map(\.path) == Array(favorites.reversed()))
        #expect(restored.browseFolders.map(\.path) == Array(browseRoots.reversed()))
    }

    @Test func folderShelfCanOpenChildrenEvenWhenSubfoldersAreIncluded() async throws {
        let fixture = try FolderFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        let root = try fixture.makeFolder("Shoot")
        let child = root.appending(path: "Selects", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        for name in ["First.JPG", "Last.JPG"] { try Data([1]).write(to: child.appending(path: name)) }
        workspace.setFolderIncludesSubfolders(true, at: root)
        workspace.addTab(FolderLease(root))
        let parent = try #require(workspace.activeTab)
        await parent.scanTask?.value
        #expect(parent.includesSubfolders)

        let childReference = FolderReference(path: child.path, bookmark: nil)
        workspace.openContactSheetShelfFolder(childReference, from: parent)
        await workspace.sidebarFolderTask?.value
        let opened = try #require(workspace.activeTab)
        await opened.scanTask?.value
        #expect(opened.lease.url.path == child.path)
        #expect(workspace.tabs.count == 2)
        let last = try #require(opened.visible.last)
        workspace.select(last.id)
        workspace.close(opened)
        #expect(workspace.activeTab == nil)
        #expect(workspace.browser.current == nil)
        #expect(workspace.browser.backHistory.isEmpty && workspace.browser.forwardHistory.isEmpty)
        #expect(workspace.sidebarRoots.roots.map(\.path) == [root.standardizedFileURL.path])
        let rootLocation = try #require(workspace.sidebarRoots.root(containing: root))
        workspace.openSidebarRoot(rootLocation)
        await workspace.sidebarFolderTask?.value
        while let scan = parent.scanTask { await scan.value }
        #expect(workspace.activeTab === parent)
        workspace.openContactSheetShelfFolder(childReference, from: parent)
        await workspace.sidebarFolderTask?.value
        let reopened = try #require(workspace.activeTab)
        await reopened.scanTask?.value
        #expect(reopened.focused?.filename == "Last.JPG")

        workspace.openContactSheetShelfFolder(FolderReference(path: root.path, bookmark: nil), from: reopened)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === parent)
        #expect(workspace.tabs.count == 2)
    }

    @Test func sectionReorderingRespectsDestinationEdges() {
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .favorites, onto: .open, edge: .top) == [.favorites, .open])
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .open, onto: .favorites, edge: .bottom) == [.favorites, .open])
        #expect(FolderSidebarView.reorderedSections([.favorites, .open], moving: .open, onto: .favorites, edge: .top) == [.open, .favorites])
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .open, onto: .open, edge: .top) == nil)
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .favorites, onto: .favorites, edge: .bottom) == nil)
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .favorites, onto: .open, edge: .bottom) == nil)
        #expect(FolderSidebarView.reorderedSections([.open, .favorites], moving: .open, onto: .favorites, edge: .top) == nil)
    }

    @Test func nativeMoveTargetMapsListOffsetsToSidebarInsertionOrder() throws {
        let initial = ["A", "B", "C", "D"]
        func moved(_ offsets: IndexSet, to destination: Int) throws -> [String] {
            var result = initial
            let move = try #require(FolderSidebarView.moveTarget(from: offsets, to: destination, in: result))
            _ = result.moveSidebarItems(move.moving, before: move.before, by: \.self)
            return result
        }

        #expect(try moved(IndexSet(integer: 2), to: 0) == ["C", "A", "B", "D"])
        #expect(try moved(IndexSet(integer: 0), to: 3) == ["B", "C", "A", "D"])
        #expect(try moved(IndexSet(integer: 0), to: 4) == ["B", "C", "D", "A"])
        #expect(try moved(IndexSet(integer: 1), to: 1) == initial)
        #expect(try moved(IndexSet(integer: 1), to: 2) == initial)
        #expect(try moved(IndexSet([0, 2]), to: 3) == ["B", "A", "C", "D"])
        #expect(try moved(IndexSet([0, 2]), to: 4) == ["B", "D", "A", "C"])
        #expect(FolderSidebarView.moveTarget(from: IndexSet(), to: 0, in: initial) == nil)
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
        workspace.marksStore.setRating(4, for: first.id)
        workspace.marksStore.setPortableLabel(LocalLabel.amber.title, for: first.id)
        workspace.knownLabelIDs.insert(first.id)
        tab.enabledRatings = Set(3...5)
        tab.enabledColors = [.amber]
        tab.showsFilenameFind = true
        tab.filenameQuery = "A"
        workspace.changeFilters()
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
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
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
