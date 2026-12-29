import AppKit
import SwiftUI
import Testing
@testable import FrameReviewCore
@testable import FrameReviewApp

extension ServerSessionTests {
    private func drop(_ urls: [URL], into path: URL, in workspace: Workspace) throws -> Task<Void, Never> {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects(urls.map { $0 as NSURL }))
        try #require(workspace.receivePhotoDrop(board, into: path, opensFolders: true, move: false))
        return try #require(workspace.dropTransferTask)
    }

    @Test func serverDropReservesItsFolderBeforeReceivingFiles() async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent().appending(path: "Notes.txt")
            try Data([1, 2, 3]).write(to: source)
            let child = root.appending(path: "Child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            await session.holdUpload(true)
            defer { Task { await session.holdUpload(false) } }
            let photo = server.tab.visible[0]
            let receiving = try drop([source], into: server.tab.lease.url, in: workspace)
            let rating = try #require(workspace.registerReviewMark(.rating(4), for: [photo], in: server.tab, mode: .grid))
            #expect(server.commands.first?.files == .upload && server.commands.last?.status.isQueued == true)
            server.open(["Child"])
            try await eventually { workspace.serverReview?.path == ["Child"] }
            #expect(await session.saveCount == 0)
            await session.holdUpload(false)
            await receiving.value
            await rating.value
            try await eventually { workspace.finishingServers.isEmpty }
            #expect(try Data(contentsOf: root.appending(path: "Notes.txt")) == Data([1, 2, 3]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: child.path).isEmpty)
            #expect(try await XMPStore().read(root.appending(path: "A0.jpg.xmp")).metadata.rating == 4)
        }
    }

    @Test func stoppingAnUploadBeforeDeliveryReleasesTheNextCommand() async throws {
        try await fixture { root, workspace, _, server in
            let target = try #require(ServerDropTarget(server.tab.lease.url, in: workspace))
            let receiving = try #require(target.reserveUpload(UUID()))
            defer { receiving.files.finish() }
            let photo = try #require(server.tab.focused)
            _ = try #require(workspace.registerReviewMark(.rating(5), for: [photo], in: server.tab, mode: .grid))
            await Task.yield()
            workspace.stopJob(try #require(server.copyStatus))
            try await eventually { !server.busy }
            #expect(server.undo.count == 1)
            #expect(try await XMPStore().read(root.appending(path: "A0.jpg.xmp")).metadata.rating == 5)
        }
    }

    @Test func serverDropReceivesOnlyExplicitFilesAndUndoKeepsTheMacOriginals() async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent()
            let jpeg = try Data(contentsOf: root.appending(path: "A0.jpg"))
            let names = ["Notes.txt", "Brief.pdf", "Clip.mov", "Desk.jpg", "Desk.xmp", "Orphan.xmp", "Empty"]
            for name in names + ["Desk.NEF", "Desk.wav"] {
                try (name == "Empty" ? Data() : jpeg).write(to: source.appending(path: name))
            }
            let prior = try #require(server.tab.visible.first)
            server.tab.selection = [prior.id]
            let job = try drop(names.map { source.appending(path: $0) }, into: server.tab.lease.url, in: workspace)
            await job.value
            let fm = FileManager.default
            #expect(try Set(fm.contentsOfDirectory(atPath: root.path)) == Set(names + ["A0.jpg"]))
            #expect(server.tab.visible.map(\.filename).sorted() == ["A0.jpg", "Desk.jpg"])
            #expect(server.tab.selection == [prior.id])
            #expect(await session.downloads.isEmpty)
            #expect(server.undo.count == 1)
            server.history(.undo)
            try await eventually { !server.busy }
            #expect(server.tab.visible.count == 1)
            for name in names {
                #expect(!fm.fileExists(atPath: root.appending(path: name).path))
                #expect(fm.fileExists(atPath: source.appending(path: name).path))
            }
            server.history(.redo)
            try await eventually { !server.busy }
            #expect(server.tab.visible.count == 2)
            for name in names {
                let original = try Data(contentsOf: source.appending(path: name))
                #expect(try Data(contentsOf: root.appending(path: name)) == original)
            }
        }
    }

    @Test func serverDropFromSlugResolvesThePairAndCompanionsAndUploadsInBlocks() async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent()
            let raw = Data(repeating: 74, count: 2 * SlugWire.chunk + 17)
            let image = source.appending(path: "Bird.ARW")
            try raw.write(to: image)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: source.appending(path: "Bird.jpg"))
            let photo = try #require(try PhotoLibrary.currentCapture(containing: image))
            let selection = PhotoFileSelection([photo], lease: FolderLease(source))
            try Data("Adjustment".utf8).write(to: source.appending(path: "Bird.acr"))
            let target = PhotoDropDestination(server.tab.lease.url, workspace: workspace)
            try #require(workspace.receivePhotoDrop(selection, into: target, move: false))
            await workspace.dropTransferTask?.value
            #expect(try Data(contentsOf: root.appending(path: "Bird.ARW")) == raw)
            let row = try #require(server.rows.values.first { $0.name == "Bird.ARW" })
            #expect(Set(row.files.map(\.name)) == ["Bird.ARW", "Bird.jpg", "Bird.acr"])
            let sizes = await session.uploadChunks
            #expect(sizes.count == 5 && sizes.max() == SlugWire.chunk)
            #expect(await session.copyPublications == 1)
        }
    }

    @Test func serverDropUsesTheListedChildAndKeepsTheParentSheetOpen() async throws {
        try await fixture { root, workspace, session, server in
            let fm = FileManager.default
            let child = root.appending(path: "Desk")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            server.open([], includingSubfolders: true)
            try await eventually { !server.loading }
            let tab = server.tab
            let url = ServerFolder.displayRoot.appendingPathComponent("Desk", isDirectory: true)
            let source = root.deletingLastPathComponent().appending(path: "New.jpg")
            try fm.copyItem(at: root.appending(path: "A0.jpg"), to: source)
            let job = try drop([source], into: url, in: workspace)
            await job.value
            #expect(server.tab === tab && server.path.isEmpty && server.tab.visible.count == 2)
            #expect(fm.fileExists(atPath: child.appending(path: "New.jpg").path))
            let original = try #require(tab.visible.first { $0.filename == "A0.jpg" })
            let selection = PhotoFileSelection([original], lease: tab.lease)
            let target = PhotoDropDestination(url, workspace: workspace)
            try #require(workspace.receivePhotoDrop(selection, into: target, move: false))
            try await eventually { !server.busy }
            #expect(fm.fileExists(atPath: child.appending(path: "A0.jpg").path))
            #expect(await session.downloads.isEmpty)
            #expect(await session.uploadChunks.count == 1)
            #expect(server.undo.count == 2)
        }
    }

    @Test(arguments: [true, false])
    func serverDropStopOrChangedSourceDiscardsTheUnfinishedUpload(stop: Bool) async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent().appending(path: "Large.NEF")
            try Data(repeating: 77, count: SlugWire.chunk + 512).write(to: source)
            await session.holdUpload(true)
            let job = try drop([source], into: server.tab.lease.url, in: workspace)
            let deadline = ContinuousClock.now + .seconds(5)
            while await session.uploadChunks.isEmpty && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let activity = server.copyStatus else {
                await session.holdUpload(false)
                Issue.record("No upload in Activity")
                return
            }
            #expect(activity.canStop && activity.titleOverride == "Upload Files")
            #expect(workspace.jobStatuses(includingBriefMetadataJobs: true).filter { $0.id == activity.id }.count == 1)
            if stop { workspace.stopJob(activity) }
            else { try Data([1]).write(to: source, options: .atomic) }
            await session.holdUpload(false)
            await job.value
            #expect(server.connected && server.pending == nil && server.undo.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["A0.jpg"])
            #expect(await session.copyPublications == 0)
            if stop { #expect(server.message?.contains("Stopped") == true) }
            else { #expect(server.message?.contains("changed") == true) }
        }
    }

    @Test func serverDropAfterLostReplyRecoversOnceAndRetainsUndo() async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent().appending(path: "Notes.txt")
            try Data([5]).write(to: source)
            await session.dropNextReply()
            let task = try drop([source], into: server.tab.lease.url, in: workspace)
            await task.value
            let job = try #require(server.pending)
            try #require(!server.connected && workspace.leaveSlugServer())
            let reopened = testWorkspace(supportDirectory: workspace.pendingServerSave.deletingLastPathComponent())
            let review = try await attach(reopened, session)
            defer { review.stop() }
            #expect(await session.copyPublications == 1)
            #expect(review.undo == [job] && review.pending == nil)
            review.history(.undo)
            try await eventually { !review.busy }
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Notes.txt").path))
            #expect(try Data(contentsOf: source) == Data([5]))
        }
    }

    @Test func serverDropChecksDestinationBeforeSendingAnyBytes() async throws {
        try await fixture { root, workspace, session, server in
            let source = root.deletingLastPathComponent().appending(path: "A0.jpg")
            try Data([9]).write(to: source)
            let url = server.tab.lease.url
            let task = try drop([source], into: url, in: workspace)
            await task.value
            #expect(server.message?.contains("already exists") == true)
            #expect(await session.uploadChunks.isEmpty)
            #expect(server.undo.isEmpty)
            let target = try #require(ServerDropTarget(url, in: workspace))
            server.writable = false
            #expect(!target.current && !workspace.canReceiveDrop(at: url))
            server.writable = true
            server.open([])
            try await eventually { !server.loading }
            #expect(!target.current)
            await session.hideDuplicateSupport()
            workspace.disconnectServer()
            let older = try await attach(workspace, session)
            #expect(older.connected && !older.supportsUploadFiles)
            #expect(!workspace.canReceiveDrop(at: older.tab.lease.url))
        }
    }

    @Test func serverDropHostProposesCopyAndRejectsMoveAndStaleDestinations() async throws {
        try await fixture { root, workspace, _, server in
            let source = root.deletingLastPathComponent().appending(path: "Map.pdf")
            try Data([3, 7]).write(to: source)
            let board = NSPasteboard.withUniqueName()
            try #require(board.writeObjects([source as NSURL]))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let path = server.tab.lease.url
            let host = ReviewPhotoDropHost {
                Color.clear.reviewPhotoDrop(workspace: workspace, into: path, opensFolders: true)
            }.makeHost()
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
            window.contentView = host
            for _ in 0..<3 { await Task.yield(); host.layoutSubtreeIfNeeded(); host.host.layoutSubtreeIfNeeded() }
            let sender = FolderDraggingInfo(pasteboard: board, window: window)
            host.currentModifierFlags = { [] }
            #expect(host.draggingEntered(sender) == .copy)
            host.currentModifierFlags = { .command }
            #expect(host.draggingUpdated(sender).isEmpty)
            host.currentModifierFlags = { .option }
            #expect(host.draggingUpdated(sender) == .copy)
            sender.draggingSourceOperationMask = .move
            #expect(host.draggingUpdated(sender).isEmpty)
            sender.draggingSourceOperationMask = .copy
            #expect(host.draggingUpdated(sender) == .copy)
            server.open([])
            try await eventually { !server.loading }
            #expect(!host.prepareForDragOperation(sender))
            #expect(host.draggingEntered(sender) == .copy)
            try #require(host.performDragOperation(sender))
            await workspace.dropTransferTask?.value
            #expect(try Data(contentsOf: root.appending(path: "Map.pdf")) == Data([3, 7]))
            #expect(try Data(contentsOf: source) == Data([3, 7]))
        }
    }

    @Test func serverDropKeepsOtherPhotosAndMetadataPreloaded() async throws {
        try await fixture(count: 24) { root, workspace, session, server in
            let file = root.deletingLastPathComponent().appending(path: "New.jpg")
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: file)
            try await verifyServerPreloads(workspace, session, server) { tab in
                let accepted = try drop([file], into: tab.lease.url, in: workspace)
                await accepted.value
                #expect(tab.visible.count == 25)
                #expect(await session.uploadChunks.count == 1)
            }
        }
    }
}
