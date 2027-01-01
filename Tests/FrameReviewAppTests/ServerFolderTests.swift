import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func remoteFolderShelfFollowsTheLiveListingAndRefusesStaleDestinations() async throws {
        try await fixture(count: 3) { root, workspace, _, server in
            let tab = server.tab
            let keys = Set(tab.visible.prefix(2).map(\.id))
            tab.selection = keys
            tab.scope = .selected
            workspace.updateVisible(in: tab)
            let original = workspace.browser.backDestination
            let drawer = ContactSheetFolderDrawerView(workspace: workspace, tab: tab)
            tab.folderDrawer.show(in: tab, workspace: workspace)
            #expect(tab.folderDrawer.isOpen && !tab.folderDrawer.isLoading)
            #expect(drawer.shelf.children.isEmpty && drawer.shelf.parent == nil)
            let first = root.appending(path: "First")
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
            await server.checkFolder()
            let stale = drawer.shelf
            #expect(stale.children == [.remote(["First"])])
            let later = "Festival #2 %"
            try FileManager.default.moveItem(at: first, to: root.appending(path: later))
            await server.checkFolder()
            #expect(drawer.shelf.children == [.remote([later])])
            stale.open(.remote(["First"]))
            stale.open(.remote([later, "Unlisted"]))
            stale.open(.local(FolderReference(path: root.path, bookmark: nil)))
            #expect(!server.loading && server.path.isEmpty && tab.folderDrawer.isOpen)
            try await eventually { server.fields.count == 3 }
            server.changeCaption("Hold my selection", keys: tab.visible.map(\.id))
            #expect(!drawer.shelf.canOpen)
            drawer.shelf.open(.remote([later]))
            #expect(server.dirty && server.path.isEmpty && tab.folderDrawer.isOpen)
            server.discardDraft()
            server.writable = false
            try #require(drawer.shelf.canOpen)
            let current = drawer.shelf
            current.open(.remote([later]))
            try await eventually { server.path == [later] && !server.loading }
            #expect(!tab.folderDrawer.isOpen && server.tab.visible.isEmpty)
            current.open(.remote([later]))
            #expect(!server.loading && server.path == [later])
            let child = server.tab
            child.folderDrawer.show(in: child, workspace: workspace)
            let nested = ContactSheetFolderDrawerView(workspace: workspace, tab: child).shelf
            let parent = try #require(nested.parent)
            #expect(parent == .remote([]))
            nested.open(parent)
            try await eventually { server.path.isEmpty && !server.loading }
            #expect(server.tab.scope == .selected && server.tab.selection == keys)
            #expect(server.navigation.back == [[], [later]])
            #expect(workspace.browser.backDestination == original)
        }
    }

    @Test func serverFolderHistoryUsesVisitedPathsAndRestoresTheReview() async throws {
        try await fixture(count: 4) { folder, workspace, _, server in
            for name in ["East", "West", "Other"] {
                let subfolder = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
                try FileManager.default.copyItem(at: folder.appendingPathComponent("A0.jpg"),
                                                to: subfolder.appendingPathComponent("Frame.jpg"))
            }
            let root = server.tab
            let ids = root.visible.map(\.id)
            root.reverse = true
            root.selection = [ids[1], ids[3]]
            root.scope = .selected
            root.filenameQuery = "A"
            workspace.updateVisible(in: root)
            root.inspect(ids[1], in: .grid)
            let original = workspace.browser.backDestination
            #expect(!workspace.reviewCommandAction(.folderBack, surfaceMode: .grid).isEnabled)
            server.open(["East"])
            try await eventually { !server.loading && server.path == ["East"] }
            server.open(["West"])
            try await eventually { !server.loading && server.path == ["West"] }
            let back = workspace.reviewCommandAction(.folderBack, surfaceMode: .grid)
            try #require(back.isEnabled)
            back.perform()
            try await eventually { !server.loading && server.path == ["East"] }
            back.perform()
            #expect(!server.loading)
            server.open(server.path)
            try await eventually { !server.loading }
            workspace.reviewCommandAction(.folderForward, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.path == ["West"] }
            workspace.reviewCommandAction(.openParentFolder, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.path.isEmpty }
            #expect(server.tab.reverse && server.tab.filenameQuery == "A")
            #expect(server.tab.scope == .selected && server.tab.selection == [ids[1], ids[3]])
            #expect(server.tab.focus == ids[1])
            #expect(server.tab.visible.map(\.id) == [ids[3], ids[1]])
            #expect(!workspace.reviewCommandAction(.openParentFolder, surfaceMode: .grid).isEnabled)
            workspace.reviewCommandAction(.folderBack, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.path == ["West"] }
            server.open(["Other"])
            try await eventually { !server.loading && server.path == ["Other"] }
            #expect(!workspace.reviewCommandAction(.folderForward, surfaceMode: .grid).isEnabled)
            #expect(workspace.browser.backDestination == original)
        }
    }

    @Test func serverBackWaitsForMarksAndIgnoresAFailedNavigation() async throws {
        try await fixture(count: 16) { folder, workspace, session, server in
            let child = folder.appendingPathComponent("Second")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let tab = server.tab
            let tagged = [tab.visible[0], tab.visible[15]]
            await workspace.registerReviewMark(.tag(true), for: tagged, in: tab, mode: .grid)?.value
            tab.scope = .picks
            workspace.updateVisible(in: tab)
            try await eventually { tab.visible.count == 2 }
            tab.inspect(tagged[1].id, in: .grid)
            server.open(["Second"])
            try await eventually { !server.loading && server.path == ["Second"] }
            #expect(server.undo.count == 1)
            server.open(["Missing"])
            try await eventually { !server.loading && !server.connected }
            #expect(server.navigation.back == [[]] && server.navigation.forward.isEmpty)
            server.open(server.path)
            try await eventually { !server.loading && server.connected }
            await session.delayReads(true)
            workspace.reviewCommandAction(.folderBack, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.path.isEmpty }
            #expect(server.tab.isRestoringReviewPosition)
            await session.delayReads(false)
            try await eventually { server.tab.focus == tagged[1].id && server.tab.visible.count == 2 }
            #expect(server.tab.scope == .picks && !server.tab.isRestoringReviewPosition)
        }
    }

    @Test func untagEntireServerFolderChecksHiddenRowsBeforeWritingAndUndoesOneEdit() async throws {
        try await fixture(count: 18) { _, workspace, session, server in
            let tab = server.tab
            let ids = tab.visible.map(\.id)
            let tagged = [tab.visible[1], tab.visible[17]]
            await workspace.registerReviewMark(.tag(true), for: tagged, in: tab, mode: .grid)?.value
            tab.filenameQuery = "A0.jpg"
            workspace.updateVisible(in: tab)
            try #require(tab.visible.count == 1)
            tab.selection = [ids[0]]
            server.open([])
            try await eventually { !server.loading && server.connected && server.fields.count == 1 }
            #expect(workspace.knownTagCount(in: tab) == nil)
            server.writable = false
            #expect(!workspace.reviewCommandAction(.untagAll, surfaceMode: .grid).isEnabled)
            server.writable = true
            await session.delayReads(true)
            let action = workspace.reviewCommandAction(.untagAll, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            #expect(server.busy && server.canNavigate && server.canEdit)
            #expect(await session.saveCount == 1)
            await session.delayReads(false)
            try await eventually { !server.busy && server.fields.count == 18 }
            #expect(workspace.knownTagCount(in: tab) == 0)
            #expect(tab.selection == [ids[0]] && tab.focus == ids[0])
            #expect(await session.saveCount == 2)
            for id in ids {
                let row = try #require(server.rows[id])
                #expect(row.files.contains { $0.kind == .xmp } == tagged.contains { $0.id == id })
                #expect(try await session.value(row.id).tagged != true)
            }
            workspace.untagAll()
            #expect(await session.saveCount == 2)
            server.history(.undo)
            try await eventually { !server.busy && server.fields.count == 18 }
            #expect(workspace.knownTagCount(in: tab) == 2)
            #expect(tab.visible.count == 1 && tab.selection == [ids[0]])
        }
    }

    @Test func untagEntireServerFolderNeverSkipsAnUnreadablePhoto() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab
            await workspace.registerReviewMark(.tag(true), for: [tab.visible[0]], in: tab, mode: .grid)?.value
            server.fields[tab.visible[1].id]?.problem = "Unreadable sidecar."
            workspace.untagAll()
            #expect(server.message?.contains("No tags were changed") == true)
            #expect(server.fields[tab.visible[0].id]?.tagged == true)
            #expect(!server.busy && server.canNavigate)
            #expect(await session.saveCount == 1)
        }
    }
}
