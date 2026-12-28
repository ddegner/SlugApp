import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func addDay(_ name: String, in root: URL) throws -> URL {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent("A0.jpg"), to: directory.appendingPathComponent("A0.jpg"))
        return directory
    }

    @Test func remoteSubfoldersKeepTheFocusedPhotoAndRestoreTheChoicePerFolder() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let day = try addDay("Day #1 %", in: root)
            _ = try addDay("Selects", in: day)
            let tab = server.tab
            let selected = tab.visible[0].id, focus = tab.visible[1].id
            tab.selection = [selected]
            tab.inspect(focus, in: .grid)
            let initial = workspace.reviewCommandAction(.includeSubfolders, surfaceMode: .grid)
            try #require(initial.isEnabled && !initial.isChecked)
            initial.perform()
            try await eventually { !server.loading && tab.includesSubfolders && tab.visible.count == 4 }
            #expect(tab === server.tab)
            #expect(tab.focus == focus && tab.selection == [selected])
            #expect(tab.arrivals.isEmpty)
            #expect(server.folders[[]] == ["Day #1 %"])
            #expect(workspace.reviewCommandAction(.includeSubfolders, surfaceMode: .preview).isChecked)
            let photo = try #require(tab.visible.first { server.rows[$0.id]?.relativeFolder == ["Day #1 %", "Selects"] })
            #expect(photo.directory.lastPathComponent == "Selects")
            #expect(workspace.photoToolTip(for: photo, in: tab).folder?.contains("Day #1 %/Selects") == true)
            #expect(Set(tab.visible.map(\.primary.url)).count == 4)
            server.open(["Day #1 %"])
            try await eventually { !server.loading && server.path == ["Day #1 %"] }
            #expect(!server.tab.includesSubfolders && server.tab.visible.count == 1)
            initial.perform()
            #expect(!server.loading)
            workspace.reviewCommandAction(.folderBack, surfaceMode: .grid).perform()
            try await eventually { !server.loading && server.path.isEmpty }
            #expect(server.tab.includesSubfolders && server.tab.visible.count == 4)
            server.stop()
            let new = try await attach(workspace, session)
            #expect(new.tab.includesSubfolders && new.tab.visible.count == 4)
            new.subfolderAction(for: []).perform()
            try await eventually { !new.loading && !new.tab.includesSubfolders }
            #expect(new.tab.visible.count == 2)
            #expect(workspace.saved.serverFoldersIncludingSubfolders == nil)
        }
    }

    @Test func remoteSubfoldersEditUndoAndWatchOnlyTheMatchingBranch() async throws {
        try await fixture { root, workspace, session, server in
            let east = try addDay("East", in: root)
            let west = try addDay("West", in: root)
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.fields.count == 3 }
            let tab = server.tab
            let chosen = try #require(tab.visible.first { $0.directory.lastPathComponent == "East" })
            let other = try #require(tab.visible.first { $0.directory.lastPathComponent == "West" })
            tab.inspect(chosen.id, in: .grid)
            tab.selection = [chosen.id]
            await workspace.registerReviewMark(.rating(4), for: [chosen], in: tab, mode: .grid)?.value
            try await eventually { !server.busy && server.undo.count == 1 }
            let id = try #require(server.rows[chosen.id]?.id)
            let otherID = try #require(server.rows[other.id]?.id)
            #expect(try await session.value(id).values.rating == 4)
            #expect(try await session.value(otherID).values.rating != 4)
            #expect(FileManager.default.fileExists(atPath: east.appendingPathComponent("A0.jpg.xmp").path))
            #expect(!FileManager.default.fileExists(atPath: west.appendingPathComponent("A0.jpg.xmp").path))
            server.history(.undo)
            try await eventually { !server.busy && server.redo.count == 1 }
            #expect(!FileManager.default.fileExists(atPath: east.appendingPathComponent("A0.jpg.xmp").path))
            await server.checkFolder()
            await server.checkFolder()
            _ = try addDay("New", in: west)
            await server.checkFolder()
            #expect(tab.visible.count == 4)
            #expect(tab.focus == chosen.id && tab.selection == [chosen.id])
            let newest = try #require(tab.visibleArrivals.first)
            #expect(server.rows[newest]?.relativeName == "West/New/A0.jpg")
            #expect(server.fields[other.id] != nil)
        }
    }

    @Test func remoteSubfoldersWorkReadOnlyAndStayDisabledOnAnOlderServer() async throws {
        try await fixture { root, workspace, session, server in
            _ = try addDay("Read Only", in: root)
            server.writable = false
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            #expect(!server.canEdit && server.tab.includesSubfolders)
            server.stop()
            await session.hideSubfolders()
            let old = try await attach(workspace, session)
            #expect(!old.supportsSubfolders && !old.tab.includesSubfolders)
            #expect(old.tab.visible.count == 1)
            #expect(!workspace.reviewCommandAction(.includeSubfolders, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func remoteSubfoldersRecoverLostReplyAndResumeUndoWhenIncludedAgain() async throws {
        try await fixture { root, workspace, session, server in
            let child = try addDay("Day", in: root)
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.fields.count == 2 }
            let chosen = try #require(server.tab.visible.first { $0.directory.lastPathComponent == "Day" })
            await session.dropNextReply()
            server.changeCaption("Nested caption", keys: [chosen.id])
            server.applyMetadata()
            #expect(await server.readyToQuit())
            let job = try #require(server.pending)
            #expect(!server.connected && workspace.leaveSlugServer())
            let saved = try #require(try PendingServerSave.read(at: workspace.pendingServerSave))
            #expect(saved.includesSubfolders == true && saved.targets.map(\.name) == ["Day/A0.jpg"])
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(await session.saveCount == 1)
            #expect(review.undo == [job] && review.tab.includesSubfolders && review.tab.visible.count == 2)
            let sidecar = child.appendingPathComponent("A0.jpg.xmp")
            #expect(try await XMPStore().read(sidecar).metadata.caption == "Nested caption")
            review.subfolderAction(for: []).perform()
            try await eventually { !review.loading && !review.tab.includesSubfolders }
            #expect(!reopened.reviewCommandAction(.undoReview, surfaceMode: .grid).isEnabled)
            review.subfolderAction(for: []).perform()
            try await eventually { !review.loading && review.tab.includesSubfolders }
            let undo = reopened.reviewCommandAction(.undoReview, surfaceMode: .grid)
            try #require(undo.isEnabled)
            undo.perform()
            try await eventually { !review.busy && review.redo.count == 1 }
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("A0.jpg.xmp").path))
        }
    }

    @Test func remoteSubfoldersKeepPreloadingBoundedAndTakeNewArrivalsFromEmptyBranches() async throws {
        try await fixture { root, workspace, session, server in
            let day = try addDay("Day", in: root)
            let empty = day.appendingPathComponent("Empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
            for index in 1..<33 {
                try FileManager.default.copyItem(at: day.appendingPathComponent("A0.jpg"),
                    to: day.appendingPathComponent("A\(index).jpg"))
            }
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.fields.count == 12 }
            #expect(server.tab.visible.count == 34)
            #expect(await session.downloads.isEmpty)
            let target = try #require(server.tab.visible.last)
            server.tab.inspect(target.id, in: .preview)
            server.requestFields([target.id])
            try await eventually { server.fields[target.id] != nil }
            let row = try #require(server.rows[target.id])
            let reads = await session.reads.filter { $0 == row.id }.count
            try FileManager.default.copyItem(at: day.appendingPathComponent("A0.jpg"), to: empty.appendingPathComponent("A0.jpg"))
            await server.checkFolder()
            #expect(server.tab.visible.count == 35 && server.tab.visibleArrivals.count == 1)
            #expect(server.tab.focus == target.id)
            #expect(await session.reads.filter { $0 == row.id }.count == reads)
            #expect(await session.downloads.isEmpty)
            #expect(workspace.reviewCommandAction(.includeSubfolders, surfaceMode: .preview).isChecked)
        }
    }

    @Test func remoteSubfoldersDownloadTheChosenLayoutWithSidecars() async throws {
        try await fixture { root, _, session, server in
            let day = try addDay("Day #1 %", in: root)
            let nested = try addDay("Edits", in: day)
            let note = Data("audio".utf8)
            try note.write(to: nested.appending(path: "A0.wav"))
            let images = try Data(contentsOf: nested.appending(path: "A0.jpg")) + Data("nested".utf8)
            try images.write(to: nested.appending(path: "A0.jpg"))
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 3 }
            server.writable = false
            server.includeCompanions = true
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let destination = root.deletingLastPathComponent().appending(path: "Download")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            server.downloadAction { picker in
                #expect(!picker.subfolders.isHidden && picker.subfolders.state == .on)
                let controls = picker.accessory()
                #expect(picker.subfolders.isDescendant(of: controls))
                return destination
            }.perform()
            try await eventually { !server.busy }
            #expect(await session.downloads.count == 3)
            let local = destination.appending(path: "Day #1 %/Edits")
            #expect(try Data(contentsOf: local.appending(path: "A0.wav")) == note)
            #expect(try Data(contentsOf: local.appending(path: "A0.jpg")) == images)
            #expect(try Data(contentsOf: destination.appending(path: "A0.jpg")) == Data(contentsOf: root.appending(path: "A0.jpg")))
            #expect(FileManager.default.fileExists(atPath: destination.appending(path: "Day #1 %/A0.jpg").path))
            let flat = destination.appending(path: "Flat")
            try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: false)
            server.tab.selection = [try #require(server.tab.visible.first { $0.directory.lastPathComponent == "Edits" }?.id)]
            server.downloadAction { picker in
                picker.subfolders.state = .off
                picker.sidecars.state = .off
                return flat
            }.perform()
            try await eventually { !server.busy }
            #expect(try FileManager.default.contentsOfDirectory(atPath: flat.path) == ["A0.jpg"])
            #expect(try Data(contentsOf: flat.appending(path: "A0.jpg")) == images)
        }
    }

    @Test(arguments: [false, true])
    func remoteSubfoldersRejectDuplicateNamesAndLinksBeforeDownloading(link: Bool) async throws {
        try await fixture { root, _, session, server in
            _ = try addDay("Child", in: root)
            let destination = root.deletingLastPathComponent().appending(path: "Download")
            let fm = FileManager.default
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            if link {
                let outside = root.deletingLastPathComponent().appending(path: "Other")
                try fm.createDirectory(at: outside, withIntermediateDirectories: false)
                try fm.createSymbolicLink(at: destination.appending(path: "Child"), withDestinationURL: outside)
            }
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.subfolders.state = link ? .on : .off
                return destination
            }.perform()
            try await eventually { !server.busy }
            #expect(server.message != nil)
            #expect(await session.downloads.isEmpty)
            #expect(!fm.fileExists(atPath: destination.appending(path: "A0.jpg").path))
            #expect(!fm.fileExists(atPath: destination.appending(path: "Child/A0.jpg").path))
        }
    }

    @Test(arguments: [false, true])
    func remoteSubfoldersStopOrRefusalLeavesAUsableTopLevelSheet(refusal: Bool) async throws {
        try await fixture { root, workspace, session, server in
            _ = try addDay("Day", in: root)
            let key = try #require(server.tab.visible.first?.id)
            server.tab.selection = [key]
            await session.slowTree(refuse: refusal)
            server.subfolderAction(for: []).perform()
            if !refusal {
                try await eventually { server.subfolderScan?.canStop == true }
                let end = ContinuousClock.now + .seconds(4)
                while await session.treePages == 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
                #expect(await session.treePages == 1)
                let job = try #require(server.subfolderScan)
                workspace.stopJob(job)
                #expect(server.subfolderScan?.canStop == false)
            }
            try await eventually { !server.loading }
            try #require(server.connected && server.tab.visible.map(\.id) == [key])
            #expect(server.subfolderScan == nil && !server.tab.includesSubfolders)
            #expect(!server.includesSubfolders(at: []) && server.tab.selection == [key])
            #expect(server.message?.contains("Showing this folder only") == true)
            let top = try #require(server.tab.visible.first)
            await workspace.registerReviewMark(.rating(3), for: [top], in: server.tab, mode: .grid)?.value
            let row = try #require(server.rows[key])
            #expect(try await session.value(row.id).values.rating == 3)
        }
    }
}
