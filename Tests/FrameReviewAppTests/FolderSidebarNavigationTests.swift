import AppKit
import Foundation
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp
@testable import SlugWorker

@MainActor
@Suite(.serialized)
struct FolderSidebarNavigationTests {
    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func visibleFoldersStartTheWindowAndReturnFocusesTheContactSheetGrid(role: ReviewWindow) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Shoot")
        let child = try fixture.folder("Shoot/Selects")
        for folder in [root, child] { try Data([1]).write(to: folder.appending(path: "A.JPG")) }
        try Data([2]).write(to: child.appending(path: "B.JPG"))
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let foldersKey = role == .contactSheet ? "reviewContactSheetShowsSources" : "reviewPreviewShowsFolders"
        fixture.defaults.set(true, forKey: foldersKey)
        fixture.defaults.set(false, forKey: "reviewPreviewShowsDetails")
        workspace.preferences.showInspector = false
        workspace.addTab(FolderLease(root))
        await settle(workspace)
        workspace.activeTab?.mode = role == .contactSheet ? .grid : .preview
        let (host, window) = reviewWindow(workspace, role: role)
        defer {
            workspace.windowRouter.register(nil, as: role)
            window.close()
        }
        let outline = try await outline(in: host.view)
        try await wait(host.view) { outline.selectedRow == 2 && expandable(outline, at: 2) }
        #expect(window.firstResponder === outline)
        let item: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(item)
        try await wait(host.view) { outline.numberOfRows == 8 }
        try key(125, in: window)
        try await wait(host.view) { outline.selectedRow == 3 }
        #expect(workspace.browser.current?.reference.path == root.path)
        #expect(window.firstResponder === outline)
        try key(36, characters: "\r", in: window)
        await settle(workspace)
        try await wait(host.view) { workspace.browser.current?.reference.path == child.path }

        let coordinator = workspace.focusCoordinator(for: role)
        let photo: ReviewFocusTarget = role == .contactSheet ? .grid : .filmstrip
        func tab(backwards: Bool = false) async throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: backwards ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: backwards ? "\u{19}" : "\t",
                charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            #expect(workspace.handleReviewTab(event, in: window, role: role))
            await layout(host.view)
        }
        if role == .contactSheet {
            let opened = try #require(workspace.activeTab)
            let grid = try #require(GridSurface.find(in: host.view, for: opened))
            let mounts = try #require(grid.backgroundView as? ContactSheetMounts)
            let inactive = ReviewWindowContrast(active: false, increased: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            #expect(window.firstResponder === grid)
            #expect(mounts.alphaValue == 1)
            let right = try keyEvent(124, in: window)
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            #expect(opened.focus == opened.visible.last?.id)
            let focused = opened.focus
            let selection = opened.selection
            try await tab(backwards: true)
            #expect(window.firstResponder === outline)
            #expect(abs(mounts.alphaValue - inactive.indicators) < 0.001)
            // Reopening the same folder keeps the grid and the photographer's place.
            try key(76, characters: "\u{3}", in: window)
            await settle(workspace)
            await layout(host.view)
            #expect(window.firstResponder === grid)
            #expect(mounts.alphaValue == 1)
            #expect(opened.focus == focused)
            #expect(opened.selection == selection)
        } else {
            #expect(window.firstResponder === outline)
            try await tab()
        }
        #expect(coordinator.actualTarget(in: window) == photo)
        workspace.windowRouter.register(window, as: role)
        await layout(host.view)
        #expect(coordinator.actualTarget(in: window) == photo)
        try await tab(backwards: true)
        #expect(window.firstResponder === outline)
        fixture.defaults.set(false, forKey: foldersKey)
        try await wait(host.view) { coordinator.folderNavigation == nil }
        #expect(window.firstResponder !== outline)
        for backwards in [false, true] {
            try await tab(backwards: backwards)
            #expect(coordinator.actualTarget(in: window) == photo)
        }
        fixture.defaults.set(true, forKey: foldersKey)
        try await wait(host.view) { coordinator.folderNavigation != nil }
        #expect(coordinator.actualTarget(in: window) == photo)
        try await tab(backwards: true)
        #expect(window.firstResponder === outline)

        // A narrow window can temporarily remove the pane without changing its preference.
        window.setContentSize(NSSize(width: 505, height: 720))
        try await wait(host.view) { coordinator.folderNavigation == nil }
        #expect(fixture.defaults.bool(forKey: foldersKey))
        try await tab(backwards: true)
        #expect(coordinator.actualTarget(in: window) == photo)
        window.setContentSize(NSSize(width: 1120, height: 720))
        try await wait(host.view) { coordinator.folderNavigation != nil }
        #expect(coordinator.actualTarget(in: window) == photo)

        if role == .preview {
            workspace.reviewCommandAction(.toggleFilmstrip, surfaceMode: .preview).perform()
            try await wait(host.view) { workspace.previewSession?.panes.visible == [.folders] }
            try await tab(backwards: true)
            #expect(window.firstResponder === outline)
            try await tab()
            #expect(coordinator.actualTarget(in: window) == .canvas)
            #expect(window.firstResponder !== outline)
        }
    }

    enum LocalScan: CaseIterable { case empty, photos, movedOn }

    @Test(arguments: LocalScan.allCases)
    func onlyTheFirstVisibleBatchCanMoveFocusFromFolders(scan: LocalScan) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Shoot")
        let child = try fixture.folder("Shoot/Selects")
        try Data([1]).write(to: root.appending(path: "Parent.JPG"))
        if scan != .empty {
            for index in 0..<65 { try Data([1]).write(to: child.appending(path: "\(index).JPG")) }
        }
        let (stream, feed) = AsyncThrowingStream<FolderScan, any Error>.makeStream()
        defer { feed.finish() }
        var firstScan = true
        let workspace = fixture.workspace { url, previous, observer in
            if firstScan && url.path == child.path {
                firstScan = false
                return stream
            }
            return PhotoLibrary.scan(url, previousCaptures: previous, observe: observer)
        }
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.addTab(FolderLease(root))
        await settle(workspace)
        let (host, window) = reviewWindow(workspace, role: .contactSheet)
        defer { workspace.windowRouter.register(nil, as: .contactSheet); window.close() }
        let list = try await outline(in: host.view)
        try await wait(host.view) { list.selectedRow == 2 && expandable(list, at: 2) }
        list.expandItem(try #require(list.item(atRow: 2)))
        try await wait(host.view) { list.numberOfRows == 8 }
        try key(125, in: window)
        try await wait(host.view) { list.selectedRow == 3 }
        try key(36, characters: "\r", in: window)
        try await wait(host.view) { !firstScan }
        let tab = try #require(workspace.activeTab)
        #expect(tab.visible.isEmpty && window.firstResponder === list)
        if scan == .movedOn {
            try key(126, in: window)
            try await wait(host.view) { list.selectedRow == 2 }
        }
        for try await batch in PhotoLibrary.scan(child) {
            feed.yield(batch)
            if !batch.isComplete {
                try await wait(host.view) { !tab.visible.isEmpty }
                #expect(tab.isLoading)
                if scan == .photos {
                    #expect(window.firstResponder === GridSurface.find(in: host.view, for: tab))
                }
            }
        }
        feed.finish()
        await settle(workspace)
        await layout(host.view)
        if scan == .empty {
            #expect(tab.visible.isEmpty && window.firstResponder === list)
            try key(126, in: window)
            try await wait(host.view) { list.selectedRow == 2 }
            try Data([1]).write(to: child.appending(path: "Arrival.JPG"))
            workspace.scan(tab)
            try await wait(host.view) { tab.visible.count == 1 }
        }
        if scan == .photos {
            #expect(window.firstResponder === GridSurface.find(in: host.view, for: tab))
        } else {
            #expect(window.firstResponder === list && list.selectedRow == 2)
        }
    }

    @Test func contextMenuOpensTheClickedFolderAndRestoresItsSelection() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Shoot")
        let child = try fixture.folder("Shoot/Child")
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.addTab(FolderLease(root))
        await settle(workspace)
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { expandable(outline, at: 2) }
        let rootItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(rootItem)
        try await wait(host) { outline.numberOfRows == 8 }

        let childMenu = try contextMenu(in: outline, row: 3, window: window)
        #expect(childMenu.items.filter { !$0.isSeparatorItem }.map(\.title) == [
            "Open in \(AppMetadata.displayName)", "Open in Finder", "Move to Trash", "Get Info", "Rename", "Duplicate",
            "Include Subfolders", "Copy Full Folder Path",
        ])
        let trash = try #require(childMenu.item(withTitle: "Move to Trash"))
        #expect(trash.image != nil)
        let trashIndex = childMenu.index(of: trash)
        #expect(childMenu.items[trashIndex - 1].isSeparatorItem && childMenu.items[trashIndex + 1].isSeparatorItem)
        #expect(workspace.browser.current?.reference.path == root.path)
        try openFolder(from: childMenu)
        await settle(workspace)
        try await wait(host) { outline.selectedRow == 3 }
        #expect(workspace.browser.current?.reference.path == child.path)

        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        await layout(host)
        #expect(outline.selectedRow == 2)
        #expect(workspace.browser.current?.reference.path == child.path)
        let history = workspace.browser.backHistory
        try openFolder(from: contextMenu(in: outline, row: 3, window: window))
        await settle(workspace)
        await layout(host)
        #expect(outline.selectedRow == 3)
        #expect(workspace.browser.backHistory == history)

        let rootMenu = try contextMenu(in: outline, row: 2, window: window)
        #expect(rootMenu.item(withTitle: "Open in Finder") != nil)
        #expect(rootMenu.items.last?.title == "Remove from Folders")
        try openFolder(from: rootMenu)
        await settle(workspace)
        try await wait(host) { outline.selectedRow == 2 }
        #expect(workspace.browser.current?.reference.path == root.path)
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func arrowsAndTypeaheadHighlightUntilReturnOpensTheFolderOnce(role: ReviewWindow) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Shoot")
        let alpha = try fixture.folder("Shoot/Alpha")
        let beta = try fixture.folder("Shoot/Beta")
        let favorite = try fixture.folder("Favorite")
        let delivery = try fixture.folder("Favorite/Delivery")
        for (directory, name) in [(folder, "Root.JPG"), (alpha, "Alpha.JPG"), (beta, "Beta.JPG"),
                                  (favorite, "Favorite.JPG"), (delivery, "Delivery.JPG")] {
            try Data([1]).write(to: directory.appending(path: name))
        }
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.setFolderFavorite(true, at: favorite)
        workspace.addTab(FolderLease(folder))
        await settle(workspace)
        let root = try #require(workspace.sidebarRoots.root(containing: folder))
        let (host, window) = sidebar(workspace, defaults: fixture.defaults, role: role)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.numberOfRows == 8 && expandable(outline, at: 2) }
        let folderItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(folderItem)
        try await wait(host) { outline.numberOfRows == 10 }
        let history = workspace.browser.backHistory

        // Native outline synchronization is highlight-only, including collapse/reveal callbacks.
        outline.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        await layout(host)
        #expect(workspace.browser.current?.reference.path == folder.path)
        #expect(workspace.browser.backHistory == history)
        outline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        try #require(window.makeFirstResponder(outline))
        await layout(host)
        try key(126, in: window)
        try await wait(host) { outline.selectedRow == 1 } // Open Folder…
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 2 }
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 3 }
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 4 }
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 6 } // Add Favorite…
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 7 }
        try key(126, in: window)
        try await wait(host) { outline.selectedRow == 6 }
        #expect(workspace.folderPicker == nil)
        #expect(window.firstResponder === outline)
        try key(126, in: window)
        try await wait(host) { outline.selectedRow == 4 }
        try key(126, in: window)
        try await wait(host) { outline.selectedRow == 3 }
        #expect(workspace.browser.current?.reference.path == folder.path)
        #expect(workspace.browser.backHistory == history)
        #expect(workspace.sidebarFolderTask == nil)
        try key(36, characters: "\r", in: window)
        try await wait(host) {
            workspace.browser.current?.reference.path == alpha.path && outline.selectedRow == 3
        }
        #expect(workspace.sidebarRoots.roots.map(\.id) == [root.id])
        #expect(workspace.browser.preferredSelection == .folders(rootID: root.id, path: alpha.path))
        try key(11, characters: "b", in: window)
        try await wait(host) { outline.selectedRow == 4 }
        #expect(workspace.browser.current?.reference.path == alpha.path)
        try key(76, characters: "\u{3}", in: window) // keypad Enter
        try await wait(host) { workspace.browser.current?.reference.path == beta.path && outline.selectedRow == 4 }

        // The last local row is the Favorite root, followed by the Remote group and header. Return and subsequent arrows use the same user-intent path.
        outline.selectRowIndexes(IndexSet(integer: outline.numberOfRows - 3), byExtendingSelection: false)
        try key(36, characters: "\r", in: window)
        try await wait(host) {
            workspace.browser.current?.reference.path == favorite.path
                && workspace.sidebarRoots.roots.count == 2 && outline.selectedRow == outline.numberOfRows - 3
        }
        #expect(workspace.browser.preferredSelection == .favorite(rootPath: favorite.path, path: favorite.path))
        let favoriteItem = try #require(outline.item(atRow: outline.numberOfRows - 3))
        try await wait(host) { outline.isExpandable(favoriteItem) }
        outline.expandItem(favoriteItem)
        try await wait(host) { outline.numberOfRows >= 12 }
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == outline.numberOfRows - 3 }
        #expect(workspace.browser.current?.reference.path == favorite.path)
        try key(36, characters: "\r", in: window)
        try await wait(host) {
            workspace.browser.current?.reference.path == delivery.path && outline.selectedRow == outline.numberOfRows - 3
        }
        #expect(workspace.browser.preferredSelection == .favorite(rootPath: favorite.path, path: delivery.path))
        #expect(workspace.sidebarRoots.roots.count == 2)
        let disclosureHistory = workspace.browser.backHistory
        try key(123, in: window)
        try await wait(host) { outline.selectedRow == outline.numberOfRows - 4 }
        // The folder's scan and delayed selection update must respect Left.
        await settle(workspace)
        await layout(host)
        #expect(outline.selectedRow == outline.numberOfRows - 4)
        #expect(workspace.browser.current?.reference.path == delivery.path)
        try key(124, in: window)
        try await wait(host) { outline.selectedRow == outline.numberOfRows - 3 }
        #expect(workspace.browser.current?.reference.path == delivery.path)
        #expect(workspace.browser.backHistory == disclosureHistory)
        await settle(workspace)
        let current = workspace.activeTab
        let navigationHistory = workspace.browser.backHistory
        let expandedFavoriteItem = try #require(outline.item(atRow: outline.numberOfRows - 4))
        outline.collapseItem(expandedFavoriteItem)
        try await wait(host) { outline.selectedRow == outline.numberOfRows - 3 }
        #expect(workspace.activeTab === current)
        #expect(workspace.browser.current?.reference.path == delivery.path)
        #expect(workspace.browser.backHistory == navigationHistory)
        outline.expandItem(expandedFavoriteItem)
        try await wait(host) { outline.selectedRow == outline.numberOfRows - 3 && outline.numberOfRows >= 12 }
        #expect(workspace.browser.current?.reference.path == delivery.path)
        #expect(workspace.sidebarRoots.roots.count == 2)
    }

    @Test(arguments: [false, true])
    func openingRemoteFolderGivesTheGridTheFirstArrowWhenPhotosArrive(useMenu: Bool) async throws {
        try await withRemoteSidebar { workspace, remote, session, host, window, list in
            await session.holdListings(true)
            await session.delayReads(true)
            if useMenu {
                let menu = try contextMenu(in: list, row: list.selectedRow, window: window)
                try openFolder(from: menu, title: "Open Folder")
            } else {
                try key(36, characters: "\r", in: window)
            }
            try await wait(host) { remote.loading }
            #expect(window.firstResponder === list)
            await session.holdListings(false)
            try await wait(host) { remote.tab.visible.count == 2 && GridSurface.find(in: host, for: remote.tab) != nil }
            let tab = remote.tab
            let grid = try #require(GridSurface.find(in: host, for: tab))
            #expect(window.firstResponder === grid)
            #expect(tab.focus == tab.visible[0].id && tab.selection.isEmpty)
            let right = try keyEvent(124, in: window)
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            #expect(tab.focus == tab.visible[1].id && tab.selection.isEmpty)
            await session.delayReads(false)
            try await wait(host) { remote.fields.count == 2 }
            #expect(tab.focus == tab.visible[1].id)

            // Reopening the same folder keeps the photographer's place and choices.
            let second = tab.visible[1].id
            tab.selection = [second]
            try #require(window.makeFirstResponder(list))
            await layout(host)
            await session.holdListings(true)
            try key(76, characters: "\u{3}", in: window)
            try await wait(host) { remote.loading }
            await session.holdListings(false)
            try await wait(host) { !remote.loading && GridSurface.find(in: host, for: tab) != nil }
            #expect(window.firstResponder === GridSurface.find(in: host, for: tab))
            #expect(tab.focus == second && tab.selection == [second])
        }
    }

    @Test func emptyServerFolderLeavesTheFirstArrowInFolders() async throws {
        try await withRemoteSidebar(children: [], photoCount: 0) { _, remote, _, host, window, list in
            let root = list.selectedRow
            try key(36, characters: "\r", in: window)
            try await wait(host) { remote.isActive && remote.tab.completedOnce }
            #expect(remote.tab.visible.isEmpty && window.firstResponder === list)
            try key(126, in: window)
            try await wait(host) { list.selectedRow == root - 1 }
            #expect(window.firstResponder === list)
        }
    }

    @Test(arguments: [false, true])
    func openingRemoteFolderInPreviewKeepsTheKeyboardInFolders(disclose: Bool) async throws {
        try await withRemoteSidebar(role: .preview) { workspace, remote, _, host, window, list in
            workspace.presentReviewWindow = { _ in Issue.record("Opening a folder in Preview raised another window") }
            if disclose { try key(124, in: window) }
            else { try key(36, characters: "\r", in: window) }
            try await wait(host) { remote.tab.visible.count == 2 }
            #expect(window.firstResponder === list)
        }
    }

    enum SecondAction: CaseIterable { case highlight, enter, keypad, menu }

    @Test(arguments: SecondAction.allCases)
    func delayedRemoteOpenRespectsNewerFolderNavigation(action: SecondAction) async throws {
        try await withRemoteSidebar { workspace, remote, session, host, window, list in
            // A disclosure can require the first server connection. Keep browsing in Folders.
            let root = list.selectedRow
            try key(124, in: window)
            try await wait(host) { remote.isActive && list.numberOfRows == root + 2 }
            #expect(window.firstResponder === list)
            try key(125, in: window)
            try await wait(host) { list.selectedRow == root + 1 }
            let original = remote.tab
            await session.holdListings(true)
            try key(36, characters: "\r", in: window)
            try await wait(host) { remote.loading }
            try key(126, in: window)
            try await wait(host) { list.selectedRow == root }
            switch action {
            case .highlight: break
            case .enter: try key(36, characters: "\r", in: window)
            case .keypad: try key(76, characters: "\u{3}", in: window)
            case .menu: try openFolder(from: contextMenu(in: list, row: root, window: window), title: "Open Folder")
            }
            #expect(window.firstResponder === list && remote.loading)
            await session.holdListings(false)
            try await wait(host) { remote.isActive && GridSurface.find(in: host, for: remote.tab) != nil }
            if action == .highlight {
                #expect(remote.path == ["Child"] && window.firstResponder === list)
            } else {
                #expect(remote.path.isEmpty && remote.tab === original)
                #expect(remote.navigation.back.isEmpty && remote.navigation.forward.isEmpty)
                #expect(window.firstResponder === GridSurface.find(in: host, for: original))
                #expect(await session.listings == [[], ["Child"], []])
            }
            #expect(workspace.browser.request == nil)
            #expect(list.selectedRow == root)
        }
    }

    enum FirstListing: CaseIterable { case normal, duringSave, missing }

    @Test(arguments: FirstListing.allCases)
    func onlyTheLastRemoteChoiceEntersHistory(first: FirstListing) async throws {
        try await withRemoteSidebar(children: ["First", "Middle", "Last"]) { workspace, remote, session, host, window, list in
            let shortcut = try #require(remote.location)
            try key(124, in: window)
            try await wait(host) { remote.isActive && remote.fields.count == 2 }
            let photo = try #require(remote.tab.focused)
            if first == .duringSave {
                remote.policy = .sidecar
                await session.holdSaves(true)
                remote.changeCaption("Original", keys: [photo.id])
                remote.applyMetadata()
                try await wait(host) { remote.pending != nil }
            }
            defer { Task { await session.holdSaves(false) } }
            await session.holdListings(true)
            let initial = [first == .missing ? "Gone" : "First"]
            workspace.openServerFolder(shortcut, path: initial)
            try await session.waitForListing(initial)
            workspace.openServerFolder(shortcut, path: ["Middle"])
            workspace.openServerFolder(shortcut, path: ["Last"])
            #expect(remote.path.isEmpty && window.firstResponder === list)
            await session.holdListings(false)
            try await wait(host) { workspace.serverReview?.path == ["Last"] && workspace.serverReview?.isActive == true }
            let active = try #require(workspace.serverReview)
            #expect(active.navigation.back == [[]] && active.navigation.forward.isEmpty)
            #expect(await session.listings == [[], initial, ["Last"]])
            #expect(await session.connections == 1)
            #expect(workspace.browser.request == nil)
            #expect(window.firstResponder === GridSurface.find(in: host, for: active.tab))
            if first == .duringSave {
                #expect(active !== remote && workspace.finishingServers.first === remote)
                await session.holdSaves(false)
                try await wait(host) { workspace.finishingServers.isEmpty && !active.busy }
                #expect(await session.saveCount == 1)
                #expect(active.path == ["Last"] && active.connected)
            }
        }
    }

    enum LocalAccess: CaseIterable { case granted, denied, superseded }

    @Test(arguments: LocalAccess.allCases)
    func localAndRemoteFoldersShareThePendingChoice(access: LocalAccess) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let local = try fixture.folder("Local")
        try await withRemoteSidebar { workspace, remote, session, host, window, _ in
            defer { for tab in workspace.tabs { workspace.close(tab) } }
            let shortcut = try #require(remote.location)
            try key(124, in: window)
            try await wait(host) { remote.isActive }
            let reference = FolderReference(path: local.path, bookmark: nil)
            var release: CheckedContinuation<Void, Never>?
            defer { release?.resume() }
            await session.holdListings(true)
            workspace.openServerFolder(shortcut, path: ["Child"])
            try await session.waitForListing(["Child"])
            workspace.requestFolderNavigation(FolderBrowserLocation(reference: reference), origin: .external,
                                              sidebarWindow: .contactSheet, resolve: {
                await withCheckedContinuation { release = $0 }
                if access == .denied { throw FolderAccessError.reconnect("Local") }
                return FolderLease(local)
            })
            try await wait(host) { release != nil }
            let authorization = try #require(workspace.sidebarFolderTask)
            await session.holdListings(false)
            try await session.waitForListing(["Child"], delivered: true)
            await layout(host)
            #expect(remote.loading && remote.path.isEmpty)
            if access == .superseded {
                workspace.openServerFolder(shortcut)
                // An obsolete access panel may take arbitrarily long to return.
                try await wait(host) { !remote.loading && workspace.browser.request == nil }
            }
            release?.resume()
            release = nil
            await authorization.value
            try await wait(host) { !remote.loading && workspace.browser.request == nil }
            #expect(remote.navigation.back.isEmpty && remote.path.isEmpty)
            switch access {
            case .superseded:
                #expect(authorization.isCancelled && workspace.serverReview === remote && remote.connected)
                #expect(workspace.browser.current == nil && workspace.tabs.isEmpty)
            case .denied:
                #expect(workspace.serverReview === remote && remote.isActive && workspace.browser.error != nil)
                #expect(await session.listings == [[], ["Child"], []])
                #expect(remote.tab.visible.count == 2)
            case .granted:
                #expect(workspace.serverReview == nil && workspace.browser.current?.reference.path == local.path)
                #expect(workspace.activeTab?.lease.url.path == local.path)
            }
        }
    }

    @Test func disconnectRestoresTheShortcutAfterBrowsingNestedSiblings() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let archive = try fixture.folder("Archive")
        let state = try fixture.folder("State")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
        let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
        let session = try InProcessServer(root: archive, state: state, peer: profile.namespace)
        let workspace = fixture.workspace()
        let shortcut = try workspace.serverFolders.add(ServerFolder(profile: profile, root: Directory.identifier(archive), path: []))
        for drive in ["A", "B", "C"] { _ = try fixture.folder("Archive/" + drive) }
        _ = try fixture.folder("Archive/C/Shoot/Photos")
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let list = try await outline(in: host)
        let root = list.numberOfRows - 1
        // Preview reuses its window. A zero-width Folders pane can have unloaded child rows.
        let preview = NSHostingView(rootView: FolderSidebarView(workspace: workspace, window: .preview)
            .defaultAppStorage(fixture.defaults).environment(\.reviewPaneIsVisible, false)
            .frame(width: 0, height: 760))
        let previewWindow = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 10, height: 760),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        previewWindow.isReleasedWhenClosed = false
        previewWindow.contentView = preview
        defer { previewWindow.close() }
        for (visit, name) in ["Photos", "New"].enumerated() {
            if visit == 1 { _ = try fixture.folder("Archive/C/Shoot/New") }
            let remote = ServerReview(workspace: workspace, session: session, location: shortcut)
            workspace.serverReview = remote
            defer { remote.stop() }
            remote.attach()
            remote.open([])
            try await wait(host) { remote.connected && !remote.loading && list.numberOfRows >= root + 4 }
            if visit == 0 {
                list.expandItem(list.item(atRow: root + 3))
                try await wait(host) { list.numberOfRows == root + 5 }
                list.expandItem(list.item(atRow: root + 4))
            }
            try await wait(host) { list.numberOfRows == root + 6 + visit }
            workspace.openServerFolder(shortcut, path: ["C", "Shoot", name])
            try await wait(host) { !remote.loading && list.selectedRow == root + 5 }
            previewWindow.orderBack(nil)
            let other = try await outline(in: preview)
            try await wait(preview) { other.numberOfRows == list.numberOfRows }
            previewWindow.orderOut(nil)
            let menu = try contextMenu(in: list, row: root, window: window)
            let item = try #require(menu.item(withTitle: "Disconnect"))
            try #require(item.isEnabled)
            menu.performActionForItem(at: menu.index(of: item))
            try await wait(host) { list.numberOfRows == root + 1 && workspace.serverReview == nil }
            await layout(preview)
            #expect(!remote.connected)
            #expect(workspace.serverFolders.isExpanded(shortcut.sidebarRoot.child("C").child("Shoot")))
        }
        #expect(await session.connections == 2)
        #expect(await session.disconnects == 2)
    }

    @Test func remoteOutlineKeepsItsBranchesAndSessionWhileBrowsingLocally() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let local = try fixture.folder("Local")
        let archive = try fixture.folder("Archive")
        _ = try fixture.folder("Archive/Shoot/Selects/Delivery")
        let state = try fixture.folder("State")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
        let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
        let session = try InProcessServer(root: archive, state: state, peer: profile.namespace)
        let workspace = fixture.workspace()
        workspace.addTab(FolderLease(local))
        await settle(workspace)
        let localTab = try #require(workspace.activeTab)
        defer { workspace.close(localTab) }
        let shortcut = try workspace.serverFolders.add(ServerFolder(profile: profile, root: Directory.identifier(archive), path: []))
        let remote = ServerReview(workspace: workspace, session: session, location: shortcut)
        workspace.serverReview = remote
        remote.attach()
        remote.open([])
        defer { remote.stop() }
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let list = try await outline(in: host)
        let root = 7
        try await wait(host) { remote.connected && list.numberOfRows == root + 2 && list.selectedRow == root }
        #expect(list.level(forRow: root) == list.level(forRow: 2))
        #expect(list.level(forRow: root + 1) == list.level(forRow: root) + 1)
        let original = remote.tab
        let shoot = try #require(list.item(atRow: root + 1))
        list.expandItem(shoot)
        try await wait(host) { list.numberOfRows == root + 3 }
        #expect(workspace.activeTab === original && remote.path.isEmpty && remote.navigation.back.isEmpty)

        let localRoot = try #require(workspace.sidebarRoots.root(containing: local))
        workspace.openSidebarRoot(localRoot)
        await settle(workspace)
        try await wait(host) { list.selectedRow == 2 && list.numberOfRows == root + 3 }
        #expect(workspace.serverReview == nil && workspace.activeTab === localTab)
        #expect(workspace.serverConnection(for: shortcut) === remote && remote.connected)
        #expect(!remote.canNavigate && !remote.canEdit)
        let watches = await session.watchCount
        await remote.checkFolder()
        #expect(await session.pings > 0)
        #expect(await session.watchCount == watches)
        let selects = try #require(list.item(atRow: root + 2))
        list.expandItem(selects)
        try await wait(host) { list.numberOfRows == root + 4 }
        #expect(workspace.activeTab === localTab)
        let (preview, previewWindow) = sidebar(workspace, defaults: fixture.defaults, role: .preview)
        defer { previewWindow.close() }
        let other = try await outline(in: preview)
        try await wait(preview) { other.numberOfRows == root + 4 }
        let previewShoot = try #require(other.item(atRow: root + 1))
        other.collapseItem(previewShoot)
        try await wait(host) { list.numberOfRows == root + 2 }
        let collapsed = try #require(list.item(atRow: root + 1))
        list.expandItem(collapsed)
        try await wait(preview) { other.numberOfRows == root + 4 }
        #expect(await session.folderReads == [["Shoot"], ["Shoot", "Selects"]])

        workspace.openServerFolder(shortcut, path: ["Shoot", "Selects"])
        try await wait(host) { !remote.loading && list.selectedRow == root + 2 && list.numberOfRows == root + 4 }
        #expect(workspace.serverReview === remote && remote.connected)
        #expect(await session.connections == 1)
        #expect(await session.disconnects == 0)
        workspace.activate(localTab)
        workspace.disconnectServer(remote)
        try await wait(host) { list.numberOfRows == root + 1 }
        #expect(workspace.activeTab === localTab && workspace.serverConnection(for: shortcut) == nil)
        #expect(!remote.connected)
        let restored = fixture.workspace()
        #expect(restored.serverFolders.isExpanded(shortcut.sidebarRoot.child("Shoot").child("Selects")))
        #expect(restored.serverConnection(for: shortcut) == nil)
        let (newHost, newWindow) = sidebar(restored, defaults: fixture.defaults)
        defer { newWindow.close() }
        let restoredList = try await outline(in: newHost)
        try await wait(newHost) { restoredList.numberOfRows == root + 1 }
        let reconnected = ServerReview(workspace: restored, session: session, location: shortcut)
        restored.serverReview = reconnected
        defer { reconnected.stop() }
        reconnected.attach()
        reconnected.open([])
        try await wait(newHost) { restoredList.numberOfRows == root + 4 }
        #expect(reconnected.path.isEmpty && reconnected.connected)
        #expect(await session.connections == 2)
        #expect(await session.disconnects == 1)
        #expect(await session.folderReads == [["Shoot"], ["Shoot", "Selects"], ["Shoot"], ["Shoot", "Selects"]])
    }

    @Test func clickingRemotePlusOpensThePickerAndKeepsTheCurrentFolder() async throws {
        let app = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let shoot = try fixture.folder("Shoot")
        workspace.addTab(FolderLease(shoot))
        await settle(workspace)
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.numberOfRows == 7 && outline.selectedRow == 2 }
        let header = outline.rect(ofRow: outline.numberOfRows - 1)
        // Click in the trailing icon, not the disclosure or the label.
        let point = outline.convert(NSPoint(x: outline.bounds.maxX - PaneIconButton.size, y: header.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            app.sendEvent(event)
        }
        try await wait(host) { workspace.addingServerFolder }
        #expect(workspace.browser.current?.reference.path == shoot.path)
        workspace.addingServerFolder = false
    }

    @Test func addButtonsFollowReorderedSectionsAndRemainReachableWhenCollapsed() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.defaults.set("favorites,open", forKey: "reviewFolderSidebarSectionOrder")
        fixture.defaults.set(false, forKey: "reviewFolderSidebarFavoritesExpanded")
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        let shoot = try fixture.folder("Shoot")
        workspace.addTab(FolderLease(shoot))
        await settle(workspace)
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.selectedRow == 4 }
        try #require(window.makeFirstResponder(outline))
        await layout(host)
        for row in [3, 1, 1] {
            try key(126, in: window)
            try await wait(host) { outline.selectedRow == row }
        }
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 3 }
        try key(1, characters: "s", in: window)
        try await wait(host) { outline.selectedRow == 4 }
        #expect(workspace.folderPicker == nil)
        #expect(workspace.browser.current?.reference.path == shoot.path)
        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 6 } // Add Server Folder…
        #expect(!workspace.addingServerFolder)
        try key(36, characters: "\r", in: window)
        try await wait(host) { workspace.addingServerFolder }
        #expect(workspace.browser.current?.reference.path == shoot.path)
        workspace.addingServerFolder = false
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func rightArrowKeepsTheHighlightOnTheFolderItExpands(role: ReviewWindow) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Shoot")
        let child = try fixture.folder("Shoot/Selects/Delivery")
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.addTab(FolderLease(root))
        await settle(workspace)
        let (host, window) = sidebar(workspace, defaults: fixture.defaults, role: role)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.selectedRow == 2 && expandable(outline, at: 2) }
        let rootItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(rootItem)
        try await wait(host) { outline.numberOfRows == 8 && expandable(outline, at: 3) }

        outline.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        try #require(window.makeFirstResponder(outline))
        try await wait(host) { outline.selectedRow == 3 }
        let history = workspace.browser.backHistory
        try key(124, in: window)
        try await wait(host) { outline.numberOfRows == 9 && outline.selectedRow == 3 }
        #expect(workspace.browser.current?.reference.path == root.path)
        #expect(workspace.browser.backHistory == history)

        try key(125, in: window)
        try await wait(host) { outline.selectedRow == 4 }
        #expect(workspace.browser.current?.reference.path == root.path)
        try key(36, characters: "\r", in: window)
        try await wait(host) { outline.selectedRow == 4 && workspace.browser.current?.reference.path == child.path }
    }

    @Test func removingASidebarRootKeepsItsCurrentReviewAndItsFavorite() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Shoot")
        let child = try fixture.folder("Shoot/Selects")
        try Data([1]).write(to: child.appending(path: "Select.JPG"))
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.setFolderFavorite(true, at: folder)
        workspace.addTab(FolderLease(folder))
        await settle(workspace)
        let root = try #require(workspace.sidebarRoots.root(containing: folder))
        workspace.openSidebarRoot(root, selectionPath: child.path)
        await settle(workspace)
        let current = try #require(workspace.activeTab)
        let photo = try #require(current.visible.first)
        workspace.select(photo.id)
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.numberOfRows >= 8 }
        let history = workspace.browser.backHistory
        workspace.removeSidebarRoot(root.id)
        // All three groups and headers stay visible alongside the remaining favorite.
        try await wait(host) { workspace.sidebarRoots.roots.isEmpty && outline.numberOfRows == 7 }
        #expect(workspace.activeTab === current)
        #expect(current.focused?.id == photo.id)
        #expect(workspace.browser.current?.reference.path == child.path)
        #expect(workspace.browser.backHistory == history)
        #expect(workspace.favorites.map(\.path) == [folder.path])
    }

    @Test func recreatedSidebarRestoresDeepDisclosureAndTheCurrentDescendant() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Shoot")
        let deep = try fixture.folder("Shoot/Selects/Delivery")
        try Data([1]).write(to: deep.appending(path: "Deep.JPG"))
        let workspace = fixture.workspace()
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        workspace.addTab(FolderLease(folder))
        await settle(workspace)
        let root = try #require(workspace.sidebarRoots.root(containing: folder))
        workspace.openSidebarRoot(root, selectionPath: deep.path)
        await settle(workspace)
        // Three sections and their headers plus the open root, with two descendants when expanded.
        let collapsedRowCount = 7
        let expandedRowCount = collapsedRowCount + 2
        let (firstHost, firstWindow) = sidebar(workspace, defaults: fixture.defaults)
        let firstOutline = try await outline(in: firstHost)
        try await wait(firstHost) { firstOutline.numberOfRows == expandedRowCount && firstOutline.selectedRow == 4 }
        let history = workspace.browser.backHistory
        firstWindow.contentView = nil
        firstWindow.close()
        let (host, window) = sidebar(workspace, defaults: fixture.defaults)
        defer { window.close() }
        let outline = try await outline(in: host)
        try await wait(host) { outline.numberOfRows == expandedRowCount && outline.selectedRow == 4 }
        #expect(workspace.browser.current?.reference.path == deep.path)
        #expect(workspace.browser.backHistory == history)
        let rootItem: Any = try #require(outline.item(atRow: 2))
        outline.collapseItem(rootItem)
        try await wait(host) { outline.numberOfRows == collapsedRowCount && outline.selectedRow == 2 }
        #expect(workspace.browser.current?.reference.path == deep.path)
        let collapsedItem: Any = try #require(outline.item(atRow: 2))
        outline.expandItem(collapsedItem)
        try await wait(host) { outline.numberOfRows == expandedRowCount && outline.selectedRow == 4 }
        #expect(workspace.browser.backHistory == history)
    }

    private func contextMenu(in outline: NSOutlineView, row: Int, window: NSWindow) throws -> NSMenu {
        let rowFrame = outline.rect(ofRow: row)
        let point = outline.convert(NSPoint(x: rowFrame.midX, y: rowFrame.midY), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil,
                                                   eventNumber: 1, clickCount: 1, pressure: 1))
        return try #require(outline.menu(for: event))
    }

    private func openFolder(from menu: NSMenu, title: String = "Open in \(AppMetadata.displayName)") throws {
        let item = try #require(menu.item(withTitle: title))
        try #require(item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
    }

    private func key(_ code: UInt16, characters: String? = nil, in window: NSWindow) throws {
        window.sendEvent(try keyEvent(code, characters: characters, in: window))
    }

    private func keyEvent(_ code: UInt16, characters: String? = nil, in window: NSWindow) throws -> NSEvent {
        let arrow: Int = switch code {
        case 123: NSLeftArrowFunctionKey
        case 124: NSRightArrowFunctionKey
        case 125: NSDownArrowFunctionKey
        default: NSUpArrowFunctionKey
        }
        let text = characters ?? String(UnicodeScalar(arrow)!)
        return try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil,
                                            characters: text, charactersIgnoringModifiers: text,
                                            isARepeat: false, keyCode: code))
    }

    private func settle(_ workspace: Workspace) async {
        await workspace.sidebarFolderTask?.value
        while let tab = workspace.activeTab, let scan = tab.scanTask { await scan.value }
    }

    private func expandable(_ outline: NSOutlineView, at row: Int) -> Bool {
        guard let item = outline.item(atRow: row) else { return false }
        return outline.isExpandable(item)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func layout(_ host: NSView) async {
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); await Task.yield() }
    }

    private func outline(in host: NSView) async throws -> NSOutlineView {
        try await wait(host) { descendants(host).contains { $0 is NSOutlineView } }
        return try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
    }

    private func withRemoteSidebar(
        role: ReviewWindow = .contactSheet, children: [String] = ["Child"], photoCount: Int = 2,
        _ test: (Workspace, ServerReview, InProcessServer, NSView, NSWindow, NSOutlineView) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await ServerSessionTests().withServerFolders(count: photoCount) { archive, state in
            for name in children {
                let child = archive.appending(path: name)
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                try FileManager.default.copyItem(at: archive.appending(path: "A0.jpg"), to: child.appending(path: "A0.jpg"))
            }
            let profile = try JSONDecoder().decode(SlugProfile.self, from: Data(#"{"host":"studio","user":"editor","hostKey":"test"}"#.utf8))
            let session = try InProcessServer(root: archive, state: state, peer: profile.namespace)
            let workspace = fixture.workspace()
            workspace.preferences.showInspector = false
            let shortcut = try workspace.serverFolders.add(ServerFolder(profile: profile, root: Directory.identifier(archive),
                                                                          path: [], name: "Remote shoot"))
            let remote = ServerReview(workspace: workspace, session: session, location: shortcut)
            workspace.idleServers[shortcut.profileID] = remote
            fixture.defaults.set(true, forKey: "reviewPreviewShowsFolders")
            fixture.defaults.set(false, forKey: "reviewPreviewShowsDetails")
            let (host, window) = reviewWindow(workspace, role: role)
            defer {
                if workspace.serverReview !== remote { workspace.serverReview?.stop() }
                remote.stop()
                workspace.windowRouter.register(nil, as: role)
                window.close()
            }
            let list = try await outline(in: host.view)
            try await wait(host.view) { window.firstResponder === list }
            try key(15, characters: "r", in: window)
            try await wait(host.view) { list.selectedRow == list.numberOfRows - 1 }
            try await test(workspace, remote, session, host.view, window, list)
        }
    }

    private func reviewWindow(_ workspace: Workspace, role: ReviewWindow) -> (NSViewController, NSWindow) {
        let view = role == .contactSheet ? AnyView(WorkspaceView(workspace: workspace))
                                        : AnyView(PreviewWindowView(workspace: workspace))
        // SwiftPM's offscreen host may not be the foreground app. Model an active window
        // without stealing focus from the desktop. The UI test covers native key delivery.
        let host = NSHostingController(rootView: view.defaultAppStorage(workspace.defaults).environment(\.appearsActive, true))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        workspace.windowRouter.register(window, as: role)
        window.orderBack(nil)
        return (host, window)
    }

    private func sidebar(_ workspace: Workspace, defaults: UserDefaults,
                         role: ReviewWindow = .contactSheet) -> (NSHostingView<AnyView>, NSWindow) {
        let host = NSHostingView(rootView: AnyView(FolderSidebarView(workspace: workspace, window: role)
            .defaultAppStorage(defaults).frame(width: 340, height: 820)))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 340, height: 820),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (host, window)
    }

    private func wait(_ host: NSView, file: String = #fileID, line: Int = #line, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            await layout(host)
            if predicate() { return }
            guard ContinuousClock.now < deadline else {
                let outline = descendants(host).compactMap { $0 as? NSOutlineView }.first
                throw NSError(domain: "FolderSidebarNavigationTests", code: 1, userInfo: [NSLocalizedDescriptionKey:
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
            let directory = testPrivateDirectory
                .appending(path: "FrameReview-FinderSidebar-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = testDefaultsDomain("FrameReview.FinderSidebar.\(UUID())")
            defaults = try #require(UserDefaults(suiteName: domain))
            defaults.set("open,favorites", forKey: "reviewFolderSidebarSectionOrder")
            defaults.set(true, forKey: "reviewFolderSidebarOpenExpanded")
            defaults.set(true, forKey: "reviewFolderSidebarFavoritesExpanded")
        }

        func folder(_ path: String) throws -> URL {
            let folder = root.appending(path: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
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
