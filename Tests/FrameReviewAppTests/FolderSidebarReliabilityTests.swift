import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct FolderSidebarReliabilityTests {
    @Test func concurrentDescendantsShareTheFavoriteRootResolutionAndInvalidateOldRequests() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Favorite")
        let node = FolderSidebarNode(FolderReference(path: root.path, bookmark: nil))
        var resolutions = 0
        let lease = FolderLease(root)
        let tasks = (0..<24).map { _ in
            Task { @MainActor in
                try await node.rootLease(for: AnyHashable(1)) {
                    resolutions += 1
                    try await Task.sleep(for: .milliseconds(30))
                    return lease
                }
            }
        }
        for task in tasks { #expect(try await task.value === lease) }
        #expect(resolutions == 1)

        var continuation: CheckedContinuation<Void, Never>?
        let stale = Task { @MainActor in
            try await node.rootLease(for: AnyHashable(2)) {
                await withCheckedContinuation { continuation = $0 }
                return lease
            }
        }
        try await wait { continuation != nil }
        let replacement = FolderLease(root)
        #expect(try await node.rootLease(for: AnyHashable(3), resolve: { replacement }) === replacement)
        continuation?.resume()
        do {
            _ = try await stale.value
            Issue.record("A superseded root resolution must not publish its old lease")
        } catch is CancellationError {}
        #expect(try await node.rootLease(for: AnyHashable(3), resolve: {
            Issue.record("The current root lease should remain cached")
            return lease
        }) === replacement)
    }

    @Test func directoryWatcherBudgetKeepsOverflowListingsLiveAndReleasesResources() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace()
        let count = workspace.folderObservationBudget.maximum + 12
        let folders = try (0..<count).map { try fixture.folder("Folder \($0)") }
        var listings: [Int: [FolderReference]] = [:]
        let tasks = folders.enumerated().map { index, folder in
            Task { @MainActor in
                do {
                    for try await children in workspace.openFolderChildrenUpdates(FolderLease(folder)) {
                        listings[index] = children
                    }
                } catch {
                    if !Task.isCancelled { Issue.record(error) }
                }
            }
        }
        defer { tasks.forEach { $0.cancel() } }
        try await wait { listings.count == count }
        #expect(workspace.folderObservationBudget.activeCount == workspace.folderObservationBudget.maximum)
        for folder in folders {
            try FileManager.default.createDirectory(at: folder.appending(path: "Arrival"), withIntermediateDirectories: false)
        }
        // This includes overflow streams using staggered polling instead of another descriptor.
        try await wait { listings.count == count && listings.values.allSatisfy { $0.map(\.name) == ["Arrival"] } }
        #expect(workspace.folderObservationBudget.activeCount <= workspace.folderObservationBudget.maximum)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        try await wait { workspace.folderObservationBudget.activeCount == 0 }
    }

    @Test func starterFoldersOfferDisclosureBeforeAccessAndExpandInPlaceAfterAGrant() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let desktop = try fixture.folder("Desktop")
        let documents = try fixture.folder("Documents")
        _ = try fixture.folder("Desktop/Delivery")
        _ = try fixture.folder("Documents/Work")
        let starters = [desktop, documents].map { FolderReference(path: $0.path, bookmark: nil) }
        let access = FolderAccess(defaults: fixture.defaults, initialFavorites: starters)
        let workspace = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"),
                                      defaults: fixture.defaults, folderAccess: access)
        let current = try fixture.folder("Current")
        workspace.addTab(FolderLease(current))
        await workspace.activeTab?.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await findOutline(in: host)
        try await wait(host) { outline.numberOfRows == 9 && expandable(outline, at: 5) && expandable(outline, at: 6) }
        #expect(workspace.folderPicker == nil)
        #expect(workspace.readingFolderListings.values.allSatisfy { $0 != desktop.path && $0 != documents.path })
        let recents = workspace.recents
        workspace.completeSidebarFavoriteAccess(desktop, for: starters[0]) {
            workspace.sidebarRoots.setExpanded(true, path: desktop.path, in: "favorite:" + desktop.path)
        }
        try #require(workspace.favorites.first?.bookmark != nil)
        try await wait(host) { outline.numberOfRows == 10 && expandable(outline, at: 7) }
        outline.collapseItem(outline.item(atRow: 5))
        try await wait(host) { outline.numberOfRows == 9 && expandable(outline, at: 5) }
        #expect(workspace.tabs.count == 1)
        #expect(workspace.recents == recents)
        #expect(FolderAccess(defaults: fixture.defaults).favorites == workspace.favorites)
    }

    @Test func starterFavoritesKeepTheirOwnGrantsWithoutRecentFoldersOrCachedAuthorizations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let desktop = try fixture.folder("Desktop")
        let documents = try fixture.folder("Documents")
        _ = try fixture.folder("Desktop/Delivery")
        _ = try fixture.folder("Documents/Work")
        let starters = [desktop, documents].map { FolderReference(path: $0.path, bookmark: nil) }
        do {
            let access = FolderAccess(defaults: fixture.defaults, initialFavorites: starters)
            for folder in [desktop, documents] { _ = access.authorize(folder) }
        }

        // Expanding alone creates no Recent. A Favorite must still work when its
        // entry has fallen out of the bounded list of authorized folders.
        fixture.defaults.removeObject(forKey: "authorizedFolders")
        let defaults = try #require(UserDefaults(suiteName: fixture.domain))
        let reopened = FolderAccess(defaults: defaults, initialFavorites: starters)
        #expect(reopened.recent.isEmpty)
        try #require(reopened.favorites.map(\.path) == starters.map(\.path))
        for (favorite, child) in zip(reopened.favorites, ["Delivery", "Work"]) {
            try #require(favorite.bookmark != nil)
            #expect(!reopened.needsInitialAccess(favorite))
            let lease = try await reopened.open(favorite)
            #expect(try FolderAccess.browseChildren(of: lease).map(\.name) == [child])
        }
    }

    @Test func bothStarterGesturesReuseAnExistingParentGrant() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = try fixture.folder("Home")
        let desktop = try fixture.folder("Home/Desktop")
        let documents = try fixture.folder("Home/Documents")
        let starters = [desktop, documents].map { FolderReference(path: $0.path, bookmark: nil) }
        let access = FolderAccess(defaults: fixture.defaults, initialFavorites: starters)
        let workspace = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"),
                                      defaults: fixture.defaults, folderAccess: access)
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let parent = access.remember(FolderLease(home), asRecent: false)
        try #require(parent.bookmark != nil)
        var expanded = false
        workspace.requestSidebarFavoriteAccess(starters[0]) { expanded = true }
        #expect(expanded && workspace.folderPicker == nil)
        #expect(workspace.tabs.isEmpty && workspace.recents.isEmpty)
        workspace.openSidebarFavorite(starters[1])
        await workspace.sidebarFolderTask?.value
        await workspace.activeTab?.scanTask?.value
        #expect(workspace.folderPicker == nil)
        #expect(workspace.activeTab?.lease.url.path == documents.path)
        #expect(workspace.favorites.allSatisfy { $0.bookmark != nil })
    }

    @Test func choosingASubfolderOpensOnlyThatFolderAndNeverReplacesAFavorite() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let documents = try fixture.folder("Documents")
        let child = try fixture.folder("Documents/Assignment")
        let starter = FolderReference(path: documents.path, bookmark: nil)
        let access = FolderAccess(defaults: fixture.defaults, initialFavorites: [starter])
        let workspace = testWorkspace(supportDirectory: fixture.root.appending(path: "Support"),
                                      defaults: fixture.defaults, folderAccess: access)
        defer { for tab in workspace.tabs { workspace.close(tab) } }

        workspace.completeSidebarFavoriteAccess(child, for: starter) {
            Issue.record("A child grant must not expand its parent")
        }
        await workspace.activeTab?.scanTask?.value
        #expect(workspace.activeTab?.lease.url.path == child.path)
        #expect(workspace.sidebarRoots.roots.map(\.path) == [child.path])
        #expect(workspace.recents.map(\.path) == [child.path])
        #expect(workspace.browser.current?.authorization?.path == child.path)
        #expect(workspace.favorites == [starter])
        #expect(FolderAccess(defaults: fixture.defaults).favorites == [starter])

        workspace.completeSidebarFavoriteAccess(documents, for: starter)
        await workspace.sidebarFolderTask?.value
        await workspace.activeTab?.scanTask?.value
        let saved = try #require(workspace.favorites.first)
        try #require(saved.bookmark != nil)
        #expect(workspace.activeTab?.lease.url.path == documents.path)
        #expect(workspace.browser.backDestination?.reference.path == child.path)
        #expect(!access.needsInitialAccess(saved))

        // A reconnect has to establish the identity of the original folder.
        let history = workspace.browser.backHistory
        let recents = workspace.recents
        workspace.completeSidebarFavoriteAccess(child, for: saved)
        #expect(workspace.activeTab?.lease.url.path == documents.path)
        #expect(workspace.favorites == [saved])
        #expect(workspace.browser.backHistory == history)
        #expect(workspace.recents == recents)
        #expect(workspace.notice?.contains(documents.path) == true)
    }

    @Test func pathOnlyFavoriteRecoversAfterVolumeReappearsWithoutHidingTheSidebar() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let current = try fixture.folder("Current")
        let favorite = try fixture.folder("Favorite")
        try FileManager.default.createDirectory(at: favorite.appending(path: "Child"), withIntermediateDirectories: false)
        fixture.defaults.set(try JSONEncoder().encode([FolderReference(path: favorite.path, bookmark: nil)]), forKey: "favoriteFolders")
        let workspace = fixture.workspace()
        workspace.addTab(FolderLease(current))
        await workspace.activeTab?.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await findOutline(in: host)
        try await wait(host) { outline.numberOfRows == 8 && expandable(outline, at: 5) }
        let revision = workspace.browseFolderRevision
        try FileManager.default.removeItem(at: favorite)
        workspace.reviewVolumeDidUnmount(at: favorite)
        try await wait(host) { !expandable(outline, at: 5) }
        #expect(workspace.browseFolderRevision > revision)
        try FileManager.default.createDirectory(at: favorite.appending(path: "Returned"), withIntermediateDirectories: true)
        workspace.reviewVolumeDidMount(at: favorite)
        try await wait(host) { expandable(outline, at: 5) }
        let item: Any = try #require(outline.item(atRow: 5))
        outline.expandItem(item)
        try await wait(host) { outline.numberOfRows == 9 }
        #expect(workspace.tabs.count == 1)
    }

    @Test func disconnectClearsExpandedOpenDescendantsAndRecoversSelection() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Open")
        let saved = try fixture.folder("Saved")
        try FileManager.default.createDirectory(at: root.appending(path: "Child/Grandchild"), withIntermediateDirectories: true)
        let workspace = fixture.workspace()
        workspace.setFolderFavorite(true, at: saved)
        workspace.addTab(FolderLease(root))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await findOutline(in: host)
        try await wait(host) { outline.numberOfRows == 8 && expandable(outline, at: 2) }
        let rootItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(rootItem)
        try await wait(host) { outline.numberOfRows == 9 && expandable(outline, at: 3) }
        let child: Any = try #require(outline.item(atRow: 3))
        outline.expandItem(child)
        try await wait(host) { outline.numberOfRows == 10 }
        outline.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        let offline = fixture.root.appending(path: "Disconnected", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: root, to: offline)
        workspace.reviewVolumeDidUnmount(at: root)
        try await wait(host) { outline.numberOfRows == 8 && !expandable(outline, at: 2) && outline.selectedRow == 2 }
        #expect(workspace.tabs.count == 1)
    }

    @Test func duplicatePersistedFavoritesAreNormalizedAfterTheMigrationMarkerIsSet() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Favorite")
        let bookmark = Data([1, 2, 3])
        fixture.defaults.set(true, forKey: "reviewBrowseFoldersMigratedToFavorites")
        fixture.defaults.set(try JSONEncoder().encode([
            FolderReference(path: folder.path, bookmark: nil), FolderReference(path: folder.path + "/", bookmark: bookmark),
            FolderReference(path: folder.path, bookmark: nil)
        ]), forKey: "favoriteFolders")
        let access = FolderAccess(defaults: fixture.defaults)
        #expect(access.favorites == [FolderReference(path: folder.path, bookmark: bookmark)])
    }

    private func expandable(_ outline: NSOutlineView, at row: Int) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.isExpandable(item)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func findOutline(in host: NSView) async throws -> NSOutlineView {
        try await wait(host) { descendants(host).contains { $0 is NSOutlineView } }
        return try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
    }

    private func sidebar(_ workspace: Workspace, defaults: UserDefaults) -> (NSHostingView<AnyView>, NSWindow) {
        let host = NSHostingView(rootView: AnyView(FolderSidebarView(workspace: workspace).defaultAppStorage(defaults)
            .frame(width: 340, height: 820)))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 340, height: 820),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (host, window)
    }

    private func wait(_ host: NSView? = nil, file: String = #fileID, line: Int = #line, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            if let host { for _ in 0..<4 { host.layoutSubtreeIfNeeded(); await Task.yield() } }
            if predicate() { return }
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "FolderSidebarReliabilityTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Timed out at \(file):\(line)"])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct Fixture {
        let root: URL
        let domain: String
        let defaults: UserDefaults

        init() throws {
            let directory = testTemporaryDirectory.appending(path: "FrameReview-FolderReliability-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = testDefaultsDomain("FrameReview.FolderReliability.\(UUID())")
            defaults = try #require(UserDefaults(suiteName: domain))
            defaults.set("open,favorites", forKey: "reviewFolderSidebarSectionOrder")
            defaults.set(true, forKey: "reviewFolderSidebarOpenExpanded")
            defaults.set(true, forKey: "reviewFolderSidebarFavoritesExpanded")
        }

        func folder(_ name: String) throws -> URL {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        @MainActor func workspace() -> Workspace {
            testWorkspace(supportDirectory: root.appending(path: "Support"), defaults: defaults, folderAccess: FolderAccess(defaults: defaults))
        }

        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
