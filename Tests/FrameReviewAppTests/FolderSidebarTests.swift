import Foundation
import SwiftUI
import Testing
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
        workspace.syncReferences()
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

    @Test func anOpenFolderCanDiscloseAndOpenItsChildAsAnIndependentTab() async throws {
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
        #expect(opened.lease.url.path == child.path)
        #expect(parent.captures.map(\.filename) == ["Parent.JPG"])
        #expect(opened.captures.map(\.filename) == ["Child.JPG"])

        workspace.activate(parent)
        workspace.openSidebarChild(reference, of: parent)
        #expect(workspace.activeTab === opened)
        #expect(workspace.tabs.count == 2)

        workspace.setFolderIncludesSubfolders(true, at: root)
        #expect(!workspace.listsSidebarChildren(in: parent))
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
        #expect(workspace.activeTab === parent)
        workspace.openContactSheetShelfFolder(childReference, from: parent)
        await workspace.sidebarFolderTask?.value
        let reopened = try #require(workspace.activeTab)
        await reopened.scanTask?.value
        #expect(reopened.focused?.filename == "First.JPG")

        workspace.openContactSheetShelfFolder(FolderReference(path: root.path, bookmark: nil), from: reopened)
        #expect(workspace.activeTab === parent)
        #expect(workspace.tabs.count == 2)
    }

    @Test func sidebarDropsUseRowEdgesAndStayInTheSameGroup() {
        typealias Item = FolderSidebarView.OrderItem
        let open = Item.section(.open)
        let browse = Item.section(.browse)
        let first = Item.open(UUID())
        let second = Item.open(UUID())
        let favorite = Item.favorite("/Favorite")
        let rows = [(open, CGRect(x: 8, y: 224, width: 180, height: 24)),
                    (browse, CGRect(x: 8, y: 180, width: 180, height: 24)),
                    (first, CGRect(x: 8, y: 132, width: 16, height: 24)),
                    (second, CGRect(x: 8, y: 88, width: 16, height: 24)),
                    (favorite, CGRect(x: 8, y: 44, width: 16, height: 24))]

        func target(_ source: Item, at y: CGFloat) -> PaneDragController<Item>.Target? {
            PaneDragController.dropTarget(for: source, at: y, in: rows) { $0.group == $1.group }
        }
        let folder = target(second, at: 148)
        #expect(folder?.item == first)
        #expect(folder?.edge == .top)
        let section = target(browse, at: 232)
        #expect(section?.item == open)
        #expect(section?.edge == .bottom)
        #expect(target(second, at: 56) == nil)
        #expect(target(second, at: 100) == nil)
        #expect(target(second, at: 168) == nil)
    }

    @Test func sidebarSectionDropsSnapAroundTheWholeSection() {
        typealias Item = FolderSidebarView.OrderItem
        let open = Item.section(.open)
        let favorites = Item.section(.favorites)
        let browse = Item.section(.browse)
        let first = Item.open(UUID())
        let last = Item.open(UUID())
        let regions = [
            (first, CGRect(x: 8, y: 240, width: 180, height: 30)),
            (last, CGRect(x: 8, y: 180, width: 180, height: 30)),
            (open, CGRect(x: 8, y: 180, width: 180, height: 120)),
            (favorites, CGRect(x: 8, y: 110, width: 180, height: 60)),
            (browse, CGRect(x: 8, y: 10, width: 180, height: 90))
        ]

        func target(_ source: Item, at y: CGFloat) -> PaneDragController<Item>.Target? {
            PaneDragController.dropTarget(for: source, at: y, in: regions, snapToSectionEdges: source.group == nil) {
                $0.group == $1.group
            }
        }
        #expect(target(browse, at: 254)?.item == open)
        #expect(target(browse, at: 254)?.edge == .top)
        #expect(target(browse, at: 196)?.item == open)
        #expect(target(browse, at: 196)?.edge == .bottom)
        #expect(target(browse, at: 178)?.item == open)
        #expect(target(browse, at: 178)?.edge == .bottom)
        #expect(target(open, at: 4)?.item == browse)
        #expect(target(open, at: 4)?.edge == .bottom)
        #expect(target(open, at: 197) == nil)

        #expect(target(last, at: 254)?.item == first)
        #expect(target(last, at: 230) == nil)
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
