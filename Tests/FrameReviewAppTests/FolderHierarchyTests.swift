import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct FolderHierarchyTests {
    @Test(arguments: [false, true], [false, true])
    func nativeOutlineDisclosesDeepOpenAndFavoriteTreesWithoutOpeningThem(favorite: Bool, including: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let open = try fixture.folder("Open Shoot")
        let saved = try fixture.folder("Saved Shoot")
        let browsing = favorite ? saved : open
        let levels = try fixture.chain(in: browsing, depth: 6)
        try Data([1]).write(to: open.appending(path: "Parent.JPG"))
        try Data([2]).write(to: levels.last!.appending(path: "Deep.JPG"))
        try FileManager.default.createSymbolicLink(at: levels[2].appending(path: "Loop"), withDestinationURL: browsing)
        var scans = 0
        let workspace = fixture.workspace(folderScanner: { url, previous, observer in
            scans += 1
            return PhotoLibrary.scan(url, previousCaptures: previous, observe: observer)
        })
        workspace.setFolderFavorite(true, at: saved)
        workspace.setFolderIncludesSubfolders(including, at: browsing)
        workspace.addTab(FolderLease(open))
        let parent = try #require(workspace.activeTab)
        await parent.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let initialCaptures = parent.captures.map(\.id)
        let initialScans = scans
        let initialRecents = workspace.recents

        let host = NSHostingView(rootView: FolderSidebarView(workspace: workspace)
            .defaultAppStorage(fixture.defaults).frame(width: 340, height: 820))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 340, height: 820),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await wait(host) { descendants(host).contains { $0 is NSOutlineView } }
        let outline = try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
        // Each section has a structural group, its header, and one collapsed root row.
        let baseRows = 6
        let rootRow = favorite ? 5 : 2
        try await wait(host) { outline.numberOfRows == baseRows && isExpandable(outline, row: rootRow) }
        let rootItem = try #require(outline.item(atRow: rootRow))
        let rootLevel = outline.level(forItem: rootItem)
        for level in 0..<levels.count {
            let row = rootRow + level
            try await wait(host) { isExpandable(outline, row: row) }
            let item: Any = try #require(outline.item(atRow: row))
            outline.expandItem(item)
            try await wait(host) { outline.numberOfRows == baseRows + level + 1 }
            let child = try #require(outline.item(atRow: row + 1))
            #expect(outline.level(forItem: child) == rootLevel + level + 1)
        }
        let deepestRow = rootRow + levels.count
        try await wait(host) { !isExpandable(outline, row: deepestRow) }
        outline.selectRowIndexes(IndexSet(integer: deepestRow), byExtendingSelection: false)
        await layout(host)
        #expect(outline.selectedRow == deepestRow)
        #expect(workspace.tabs.map(\.id) == [parent.id])
        #expect(workspace.activeTab === parent)
        #expect(workspace.sidebarFolderTask == nil)
        #expect(workspace.recents == initialRecents)
        #expect(parent.captures.map(\.id) == initialCaptures)
        #expect(scans == initialScans)

        if favorite {
            // Visible leaves keep watching their directory, so new subfolders appear without reopening the root.
            let arrival = levels.last!.appending(path: "Arrival", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: arrival, withIntermediateDirectories: false)
            try await wait(host) { isExpandable(outline, row: deepestRow) }
            let deepest: Any = try #require(outline.item(atRow: deepestRow))
            outline.expandItem(deepest)
            try await wait(host) { outline.numberOfRows == baseRows + levels.count + 1 }
            try FileManager.default.removeItem(at: arrival)
            try await wait(host) { outline.numberOfRows == baseRows + levels.count }
            #expect(workspace.tabs.map(\.id) == [parent.id])
            #expect(scans == initialScans)
        }

        // Disclosure changes do not navigate the browser. Its current root remains selected
        // after a programmatic outline highlight disappears.
        outline.selectRowIndexes(IndexSet(integer: deepestRow), byExtendingSelection: false)
        await layout(host)
        let ancestorRow = rootRow + 3
        let ancestor: Any = try #require(outline.item(atRow: ancestorRow))
        outline.collapseItem(ancestor)
        try await wait(host) { outline.numberOfRows == baseRows + 3 && outline.selectedRow == 2 }
        let currentRoot: Any = try #require(outline.item(atRow: rootRow))
        outline.collapseItem(currentRoot)
        try await wait(host) { outline.numberOfRows == baseRows && outline.selectedRow == 2 }
        #expect(workspace.activeTab === parent)
        #expect(workspace.sidebarFolderTask == nil)
    }

    @Test func deepOpenFolderNavigationReusesTabsAndPreservesIndependentScanScopes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Root")
        let deep = try #require(fixture.chain(in: root, depth: 8).last)
        let nested = deep.appending(path: "Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appending(path: "Root.JPG"))
        try Data([2]).write(to: deep.appending(path: "Deep.JPG"))
        try Data([3]).write(to: nested.appending(path: "Nested.JPG"))
        let workspace = fixture.workspace()
        workspace.setFolderIncludesSubfolders(true, at: root)
        workspace.addTab(FolderLease(root))
        let parent = try #require(workspace.activeTab)
        await parent.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        #expect(!workspace.isSidebarFolderUnavailable(parent))
        let parentCaptures = parent.captures.map(\.id)
        #expect(parentCaptures.count == 3)

        let sidebarRoot = try #require(workspace.sidebarRoots.root(containing: root))
        workspace.openSidebarRoot(sidebarRoot, selectionPath: deep.path)
        await workspace.sidebarFolderTask?.value
        let child = try #require(workspace.activeTab)
        await child.scanTask?.value
        #expect(child !== parent)
        #expect(child.lease.url.path == deep.path)
        #expect(!child.includesSubfolders)
        #expect(child.captures.map(\.filename) == ["Deep.JPG"])
        #expect(parent.includesSubfolders)
        #expect(parent.captures.map(\.id) == parentCaptures)

        workspace.activate(parent)
        workspace.openSidebarRoot(sidebarRoot, selectionPath: deep.path)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === child)
        #expect(workspace.tabs.map(\.id) == [parent.id, child.id])
        let outside = try fixture.folder("Outside")
        workspace.openSidebarRoot(sidebarRoot, selectionPath: outside.path)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === child)
        #expect(workspace.tabs.count == 2)
    }

    @Test func leftAndRightInspectParentsAndChildrenWithoutNavigating() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let open = try fixture.folder("Open")
        let saved = try fixture.folder("Favorite")
        _ = try fixture.chain(in: open, depth: 3)
        try Data([1]).write(to: open.appending(path: "Root.JPG"))
        let workspace = fixture.workspace()
        workspace.setFolderFavorite(true, at: saved)
        workspace.addTab(FolderLease(open))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let (window, host) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        try await wait(host) { descendants(host).contains { $0 is NSOutlineView } }
        let outline = try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
        let rootRow = 2
        try await wait(host) { outline.numberOfRows == 6 && isExpandable(outline, row: rootRow) }
        outline.selectRowIndexes(IndexSet(integer: rootRow), byExtendingSelection: false)
        try #require(window.makeFirstResponder(outline))
        await layout(host)
        try arrow(right: true, in: window)
        try await wait(host) { outline.numberOfRows == 7 }
        try arrow(right: true, in: window)
        try await wait(host) { outline.selectedRow == rootRow + 1 }
        try await wait(host) { isExpandable(outline, row: rootRow + 1) }
        try arrow(right: true, in: window)
        try await wait(host) { outline.numberOfRows == 8 }
        try arrow(right: true, in: window)
        try await wait(host) { outline.selectedRow == rootRow + 2 }
        try arrow(right: false, in: window)
        try await wait(host) { outline.selectedRow == rootRow + 1 }
        try arrow(right: false, in: window)
        try await wait(host) { outline.numberOfRows == 7 && outline.selectedRow == rootRow + 1 }
        try arrow(right: false, in: window)
        try await wait(host) { outline.selectedRow == rootRow }
        try arrow(right: false, in: window)
        try await wait(host) { outline.numberOfRows == 6 && outline.selectedRow == rootRow }
        #expect(workspace.tabs.map(\.id) == [tab.id])
        #expect(workspace.activeTab === tab)
        #expect(workspace.sidebarFolderTask == nil)
    }

    @Test func relocatingAnOpenRootRebuildsItsHierarchyWithoutReplacingItsTab() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.folder("Original")
        let child = original.appending(path: "Child", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        try Data([1]).write(to: original.appending(path: "Root.JPG"))
        try Data([2]).write(to: child.appending(path: "Child.JPG"))
        let saved = try fixture.folder("Favorite")
        let workspace = fixture.workspace()
        workspace.setFolderFavorite(true, at: saved)
        workspace.addTab(FolderLease(original))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let (window, host) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        try await wait(host) { descendants(host).contains { $0 is NSOutlineView } }
        let outline = try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
        try await wait(host) { outline.numberOfRows == 6 && isExpandable(outline, row: 2) }
        let originalItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(originalItem)
        try await wait(host) { outline.numberOfRows == 7 }
        outline.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        await layout(host)
        #expect(workspace.tabs.map(\.id) == [tab.id])

        let destination = fixture.root.appending(path: "Renamed", directoryHint: .isDirectory)
        let canonical = original.resolvingSymlinksInPath()
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: original)
        try FileManager.default.moveItem(at: original, to: destination)
        let move = FolderRelocation(from: original, to: destination, canonicalSource: canonical)
        workspace.relocateReviewFolder(move, into: FolderLease(destination), caseSensitive: caseSensitive)
        while let scan = tab.scanTask { await scan.value }
        #expect(workspace.activeTab === tab)
        #expect(tab.lease.url.path == destination.path)
        // The root keeps its identity and disclosure while its location is updated.
        try await wait(host) { outline.numberOfRows == 7 && isExpandable(outline, row: 2) && outline.selectedRow == 2 }
        let renamedItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(renamedItem)
        try await wait(host) { outline.numberOfRows == 7 }
        let renamedRoot = try #require(workspace.sidebarRoots.root(containing: destination))
        workspace.openSidebarRoot(renamedRoot, selectionPath: destination.appending(path: "Child").path)
        await workspace.sidebarFolderTask?.value
        let opened = try #require(workspace.activeTab)
        await opened.scanTask?.value
        #expect(opened !== tab)
        #expect(opened.lease.url.path == destination.appending(path: "Child").path)
        #expect(opened.captures.map(\.filename) == ["Child.JPG"])
    }

    @Test func favoriteDescendantsUseTheFavoriteGrantAndStopOpeningWhenTheRootIsRemoved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let current = try fixture.folder("Current")
        let saved = try fixture.folder("Favorite")
        let deep = try #require(fixture.chain(in: saved, depth: 7).last)
        try Data([1]).write(to: current.appending(path: "Current.JPG"))
        try Data([2]).write(to: deep.appending(path: "Deep.JPG"))
        let workspace = fixture.workspace()
        workspace.addTab(FolderLease(current))
        let initial = try #require(workspace.activeTab)
        await initial.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.setFolderFavorite(true, at: saved)
        let root = try #require(workspace.favorites.first)
        #expect(workspace.browseFolders.isEmpty)
        let descendant = FolderReference(path: deep.path, bookmark: nil)
        workspace.openSidebarFavorite(descendant, within: root)
        await workspace.sidebarFolderTask?.value
        let opened = try #require(workspace.activeTab)
        await opened.scanTask?.value
        #expect(opened.lease.url.path == deep.path)
        #expect(opened.captures.map(\.filename) == ["Deep.JPG"])
        #expect(workspace.tabs.map { $0.lease.url.path } == [current.path, deep.path])

        workspace.activate(initial)
        workspace.openSidebarFavorite(descendant, within: root)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === opened)
        #expect(workspace.tabs.count == 2)
        workspace.openSidebarFavorite(FolderReference(path: current.path, bookmark: nil), within: root)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === opened)

        workspace.setFolderFavorite(false, at: saved)
        workspace.activate(initial)
        workspace.openSidebarFavorite(descendant, within: root)
        await workspace.sidebarFolderTask?.value
        #expect(workspace.activeTab === initial)
        #expect(workspace.tabs.count == 2)
        #expect(workspace.favorites.isEmpty)
    }

    private func isExpandable(_ outline: NSOutlineView, row: Int) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.isExpandable(item)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func sidebar(_ workspace: Workspace, defaults: UserDefaults) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(FolderSidebarView(workspace: workspace)
            .defaultAppStorage(defaults).frame(width: 340, height: 820)))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 340, height: 820),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    private func arrow(right: Bool, in window: NSWindow) throws {
        let characters = String(UnicodeScalar(right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey)!)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 characters: characters, charactersIgnoringModifiers: characters,
                                                 isARepeat: false, keyCode: right ? 124 : 123))
        window.sendEvent(event)
    }

    private func layout(_ view: NSView) async {
        for _ in 0..<4 { view.layoutSubtreeIfNeeded(); await Task.yield() }
    }

    private func wait(_ host: NSView, file: String = #fileID, line: Int = #line, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            await layout(host)
            if predicate() { return }
            guard ContinuousClock.now < deadline else {
                let outline = descendants(host).compactMap { $0 as? NSOutlineView }.first
                throw NSError(domain: "FolderHierarchyTests", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "Timed out at \(file):\(line), rows: \(outline?.numberOfRows ?? -1), selected: \(outline?.selectedRow ?? -1)"])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct Fixture {
        let root: URL
        let domain: String
        let defaults: UserDefaults

        init() throws {
            let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "FrameReview-FolderHierarchy-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = "FrameReview.FolderHierarchy.\(UUID())"
            defaults = try #require(UserDefaults(suiteName: domain))
            defaults.set("open,favorites", forKey: "reviewFolderSidebarSectionOrder")
            defaults.set(true, forKey: "reviewFolderSidebarOpenExpanded")
            defaults.set(true, forKey: "reviewFolderSidebarFavoritesExpanded")
        }

        func folder(_ name: String) throws -> URL {
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func chain(in root: URL, depth: Int) throws -> [URL] {
            var result: [URL] = []
            var folder = root
            for level in 1...depth {
                folder.append(path: "Level \(level)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                result.append(folder)
            }
            return result
        }

        @MainActor func workspace(folderScanner: Workspace.FolderScanner? = nil) -> Workspace {
            testWorkspace(supportDirectory: root.appending(path: "Support"), defaults: defaults,
                          folderScanner: folderScanner, folderAccess: FolderAccess(defaults: defaults))
        }

        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
